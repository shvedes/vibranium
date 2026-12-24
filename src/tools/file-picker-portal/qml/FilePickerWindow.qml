pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import QtQml.Models
import Vibranium.Host 1.0
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Core 1.0
import Vibranium.Common.Io 1.0

// The picker window. The root is a holder rather than the Window itself for
// the same reason every app window in the shell is: a Window built inside a
// loaded Item is a rendered sub-surface, not a compositor toplevel.
//
// All filesystem work belongs to the native vb-app-file-manager backend in its
// own picker session (FilePickerBackend): streamed listings, stat probes,
// places/devices, mkdir, media facts and thumbnails. This file owns only
// presentation and interaction - projection (filters), selection,
// navigation history and the accept path, which stat-validates the final
// selection against current filesystem state before settling a request.
// The content the portal host window (PickerHost.qml, a VbAppWindow)
// hosts: this item fills the window, and `window` is that window. The
// host owns presentation and the backend session; this item owns the
// visit. Direct instantiation (probes) fills its parent instead. Moved
// from the shell picker feature in; the FilePicker singleton it read
// is now the injected PickerService (`service` property, `_svc` below),
// and QS-only imports became the Common tiers + Vibranium.Host.
Item {
  id: root

  anchors.fill: parent
  readonly property var window: Window.window
  // Presentation state for navigation/focus decisions: a visit is on
  // screen. This follows the request lifecycle (root._svc.isOpen), not
  // the surface's mapped edge — during _begin the surface may still be
  // mapped from the previous visit while the new visit's listing must
  // commit immediately, never fade-defer into an empty settle.
  readonly property bool _presented: root._svc.isOpen
  property var request: root._svc.current
  readonly property var prefs: root._svc.prefs
  readonly property string mode: root.request?.mode ?? "open"
  readonly property bool saveMode: root.mode === "save"
  readonly property bool folderMode: root.mode === "folder" || root.mode === "savefiles"
  readonly property bool multiple: root.request?.multiple === true
  readonly property var portalFilters: root.request?.portalFilters ?? null
  readonly property var filters: root.request?.filters ?? [{ name: "All files", globs: ["*"] }]
  readonly property int filterIndex: Math.min(root._filterIndex,
    Math.max(0, root.filters.length - 1))
  readonly property var activeFilter: root.filters[root.filterIndex]
    ?? { name: "All files", globs: ["*"] }
  readonly property var choices: root.request?.choices ?? []
  readonly property bool choicesVisible: root.choices.length > 0

  // The dedicated backend session. The host injects its instance (started
  // at request acceptance, before this content attaches) through
  // `backend`; direct instantiation falls back to a private instance with
  // the previous start/stop ownership.
  property var backend: null
  property FilePickerBackend _ownBackend: FilePickerBackend {}
  // The request service (PickerService in the portal host; a local
  // instance for direct probe instantiation). Every root._svc.*
  // read/write in this file goes through _svc.
  property var service: null
  property var _ownService: PickerService {}
  readonly property var _svc: root.service !== null ? root.service : root._ownService
  readonly property var _backend: root.backend !== null ? root.backend : root._ownBackend
  // Readiness edge for the surface skeleton: true once the current visit's
  // first listing has settled (applied or terminally failed).
  property bool _firstPageSettled: false
  readonly property bool firstPageReady: root._firstPageSettled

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
  // The views read this ListModel mirror, not `rows` directly. A projection
  // edit is then an insert/remove on the model; replacing a JS array model
  // rebuilds the ListView content item and snaps contentY to 0 for a frame.
  property ListModel _viewModel: ListModel { id: viewModel }
  property var _baseRows: []
  // While a streamed listing runs, batches project from here; the previous
  // folder's rows stay adoptable until the final reply lands.
  property var _streamRows: null
  // How many entries of the current source the projection has consumed.
  // Streamed batches append, so the projection and the model sync only
  // have to touch the tail instead of rescanning the whole listing per
  // batch (which made a 100k folder take ~50 s to settle).
  property int _projectedCount: 0
  property bool _paging: false
  property bool _loadAll: false
  property bool _loadServerSorted: false
  property bool _loadRetry: false
  property bool _pendingSelectAll: false
  property var _page: ({ cursor: "", snapshot: "", hasMore: false, truncated: false, loading: false })
  property bool loading: false
  property string loadError: ""
  property bool truncated: false
  property string notice: ""
  property string previewText: ""
  property var mediaRows: []
  property string _mediaPath: ""
  property int _mediaGen: 0
  property string pathText: ""
  property bool targetExists: false
  // The Replace verdict is asynchronous. Save stays disabled until the stat
  // probe has answered, so a quick click cannot overwrite a file the probe
  // has not seen yet.
  property bool _targetProbed: false
  property bool _kindProbed: false
  property bool replaceConfirmed: false
  property bool _validating: false
  property var _back: []
  property var _forward: []
  property var _pendingSelect: null
  property int _loadGen: 0
  property var _choiceSelections: ({})

  // The top path bar's completion state, served by one backend list of the
  // folder being typed.
  property bool pathPopupOpen: false
  property string pathDraft: ""
  property var pathSuggestions: []
  property bool _completionLoading: false
  property string _completionBase: ""
  readonly property bool pathSuggestLoading: root.pathPopupOpen && root._completionLoading
  readonly property var pathQuery: {
    const raw = String(root.pathDraft)
    if (raw.trim() === "") return { base: root.dir, prefix: "" }
    const expanded = FilePickerModel.expandHome(raw, root._svc.home)
    const absolute = FilePickerModel.isAbsolutePath(expanded) ? expanded : FilePickerModel.joinPath(root.dir, expanded)
    if (raw.endsWith("/")) return { base: FilePickerModel.normalizePath(absolute), prefix: "" }
    return { base: FilePickerModel.parentPath(absolute), prefix: FilePickerModel.basename(absolute) }
  }
  readonly property string pathBase: root.pathQuery.base
  readonly property string pathPrefix: root.pathQuery.prefix
  property int pathSuggestIndex: -1

  // Seeded from the persisted preference at construction so the first
  // paint already carries the restored width; _begin re-syncs it in case
  // prefs changed while closed, and drag commits write back via setPref.
  property real sidebarWidth: root._svc.prefs.sidebarWidth
  // Compact layout (the File Manager's rule): when the window cannot fit
  // sidebar + preview + a comfortable file viewport, the sidebar leaves
  // the layout and becomes a hover-revealed overlay on one shared reveal
  // progress; the preview leaves the layout entirely.
  readonly property bool _sidebarRequested: root._svc.prefs.bookmarksOpen === true
  readonly property bool _previewRequested: root._svc.prefs.preview === true
  readonly property real _comfortableViewport: 5 * root.cellWidth + 2 * Ui.s
  readonly property bool compactLayout: root.width > 0
    && root.width - (_sidebarRequested ? root.sidebarWidth : 0)
      - (_previewRequested ? 256 : 0) < root._comfortableViewport
  property bool _overlayOpen: false
  property bool _edgeHovered: false
  property bool _panelHovered: false
  property bool _overlayBlocked: false
  property real _overlayReveal: root._overlayOpen ? 1 : 0
  Behavior on _overlayReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  // Every modal dialog shares one appear progress, matching the File
  // Manager's prompt and network dialogs: the scrim fades while the card
  // grows from 0.97 and settles 8px upward. The kind stays set until the
  // close fade ends so the closing card keeps painting its content.
  readonly property bool _dialogOpen: root.propsOpen || root.deleteOpen
    || root.unlockOpen || root.authOpen || root.driveOpen || root.newFolderOpen
  property real _dialogReveal: 0
  property string _dialogKind: ""
  function _syncDialogReveal(kind, open) {
    if (open) {
      root._dialogKind = kind
      root._dialogReveal = 1
      return
    }
    if (root._dialogKind === kind
        && !(root.propsOpen || root.deleteOpen || root.unlockOpen
          || root.authOpen || root.driveOpen || root.newFolderOpen))
      root._dialogReveal = 0
  }
  onPropsOpenChanged: root._syncDialogReveal("props", root.propsOpen)
  onDeleteOpenChanged: root._syncDialogReveal("delete", root.deleteOpen)
  onUnlockOpenChanged: root._syncDialogReveal("unlock", root.unlockOpen)
  onAuthOpenChanged: root._syncDialogReveal("auth", root.authOpen)
  onDriveOpenChanged: root._syncDialogReveal("drive", root.driveOpen)
  onNewFolderOpenChanged: root._syncDialogReveal("newFolder", root.newFolderOpen)
  Behavior on _dialogReveal {
    enabled: MotionPolicy.enabled && root._dialogKind !== ""
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  on_DialogRevealChanged: {
    if (root._dialogReveal <= 0.001 && !root._dialogOpen) root._dialogKind = ""
  }
  onCompactLayoutChanged: root._overlayOpen = false
  onMenusOpenChanged: {
    if (root.menusOpen) {
      root._overlayBlocked = true
      root._overlayOpen = false
    } else if (!root._edgeHovered) {
      root._overlayBlocked = false
    }
  }
  property real _resizeSceneX: 0
  property real _resizeStartWidth: 202
  // The file projection never paints against the panel edges.
  readonly property real viewInset: Ui.s
  // Folder changes and view swaps fade faster than the shared fast beat.
  readonly property int fadeMs: Math.max(56, Math.round(Ui.fastMs * 0.55))
  // One wheel notch eases through this short step; trackpads stay direct.
  readonly property int scrollMs: Math.max(70, Math.round(Ui.fastMs * 0.75))
  readonly property real leftViewMargin: Ui.s
  readonly property real rightViewMargin: Ui.s
  readonly property real viewWidth: Math.max(1,
    listingArea.width - root.leftViewMargin - root.rightViewMargin)

  readonly property bool use12h: root._svc.use12h
  readonly property int zoom: root._svc.prefs.zoom ?? 0
  // The zoom-derived row/grid metrics are the shared FileListLayout
  // formulas — the File Manager's, which this picker already mirrored
  // inline; the prefs store above clamps the zoom step itself.
  readonly property int viewFont: FileListLayout.viewFont(Ui.fontS, root.zoom)
  readonly property int rowHeight: FileListLayout.rowHeight(root.zoom)
  readonly property int rowIconSize: FileListLayout.rowIconSize(root.zoom)
  readonly property real cellWidth: FileListLayout.cellWidth(root.zoom)
  readonly property real cellHeight: FileListLayout.cellHeight(root.zoom)
  readonly property bool detailsActive: root.prefs.view === "details"
  // Details columns mirror the File Manager's set and defaults: order
  // size, type, path, modified, permissions, octal, owner, group,
  // created, with the last five hidden until the header menu shows them.
  readonly property var _allColumns: [
    { key: "size", label: "Size" }, { key: "type", label: "Type" },
    { key: "path", label: "Path" }, { key: "modified", label: "Modified" },
    { key: "permissions", label: "Permissions" }, { key: "octal", label: "Octal" },
    { key: "owner", label: "Owner" }, { key: "group", label: "Group" },
    { key: "created", label: "Created" }
  ]
  readonly property var _visibleColumns: {
    const visible = root._svc.prefs.columnVisible ?? ({})
    return root._allColumns.filter(function(c) { return visible[c.key] === true })
  }
  // The conventional List view flows top-to-bottom in columns sized
  // from the names they show, like the File Manager's: each column is
  // measured from the widest name (sampled, at the live font) instead
  // of truncating every row. The measurement only runs while the list
  // is presented, and the memo keys it on the listing object, font and
  // icon size — exactly its inputs.
  property FontMetrics listMetrics: FontMetrics {
    font.family: Ui.fontFamily
    font.pixelSize: root.viewFont
  }
  property var _listColumnMemo: ({ rows: null, font: 0, icon: 0, width: 0 })
  readonly property real listColumnWidth: {
    if (root.prefs.view !== "list") return 190
    const memo = root._listColumnMemo
    if (memo.rows === root.rows && memo.font === root.viewFont
        && memo.icon === root.rowIconSize) return memo.width
    const sample = Math.min(root.rows.length, 600)
    let widest = 0
    for (let i = 0; i < sample; i++)
      widest = Math.max(widest, root.listMetrics.advanceWidth(String(root.rows[i]?.name ?? "")))
    const width = FileListLayout.columnWidth(widest, root.viewFont, root.rowIconSize, Ui.s)
    root._listColumnMemo = { rows: root.rows, font: root.viewFont,
      icon: root.rowIconSize, width: width }
    return width
  }
  function _listRowsPerColumn() {
    return FileListLayout.rowsPerColumn(listGrid.height, root.rowHeight)
  }
  function _gridColumns() {
    return Math.max(1, Math.floor(gridView.width / root.cellWidth))
  }
  property var _colWidths: root._svc.prefs.columns
  function _colW(key) {
    const widths = root._colWidths ?? ({})
    const n = Number(widths[key])
    return Number.isFinite(n) && n > 0 ? n : FileListLayout.detailColumnWidth(key)
  }
  readonly property real _visibleWidth: {
    let total = 0
    for (let i = 0; i < root._visibleColumns.length; i++)
      total += root._colW(root._visibleColumns[i].key)
    return total
  }
  readonly property real tableWidth: {
    if (root.prefs.view !== "details") return root.viewWidth
    return Math.max(root.viewWidth, 16 + 48 + root.rowIconSize
      + root._visibleWidth + 120)
  }
  readonly property real rowWidth: root.tableWidth
  readonly property int nameColumnWidth: Math.max(120,
    root.tableWidth - 16 - 48 - root.rowIconSize - root._visibleWidth)
  property real _columnStartX: 0
  property int _columnStartWidth: 0
  property string _columnKey: ""
  property string _pendingNavPath: ""
  property string _pendingView: ""
  property bool _pendingNavRemember: true
  property bool pathIsDir: false
  property string _layoutKey: ""
  property bool _scrollReset: true

  property bool _rubberActive: false
  property real _rubberStartX: 0
  property real _rubberStartY: 0
  property real _rubberX: 0
  property real _rubberY: 0

  property var _placesBackend: [{ label: "Home", path: root._svc.home, icon: "home" }]
  property var _devicesBackend: []
  property bool _devicesLoaded: false
  property bool showHiddenDevices: false
  property var _deviceRevealKeys: ({})
  property var _deviceRemoveKeys: ({})
  readonly property var hiddenDeviceKeys: Array.isArray(root.prefs.hiddenDevices)
    ? root.prefs.hiddenDevices : []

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
  property bool dirWritable: false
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
    if (root._svc.current !== null) root._begin(root._svc.current)
  }

  Component.onDestruction: {
    if (root.backend === null && root._svc.current === null) root._backend.endSession()
  }

  property Connections pickerLink: Connections {
    target: root._svc
    function onCurrentChanged() {
      if (root._svc.current !== null) root._begin(root._svc.current)
      else root._teardown()
    }
  }

  property Connections backendLink: Connections {
    target: root._backend
    function onEvent(payload) {
      if (payload.event === "changed") root._directoryChanged(payload)
      else if (payload.event === "devicesChanged") {
        devicesTimer.restart()
        root._loadNetworks()
      }
    }
    function onReadyChanged() {
      if (!root._backend.ready) return
      root._loadPlaces()
      if (root._loadRetry) {
        root._loadRetry = false
    root._pendingSelectAll = false
    root._loadAll = false
        if (root._svc.current !== null) root._loadDir()
      }
    }
    function onFailedChanged() {
      if (root._backend.failed && root._svc.current !== null)
        root._showNotice(String(root._backend.failure ?? "The file backend is unavailable"))
    }
  }

  onDirChanged: {
    root._syncFooter()
    if (root.saveMode) {
      // A folder change moves the save target even when the name field
      // stays the same string, so the old verdict no longer applies.
      root.targetExists = false
      root._targetProbed = false
      root._kindProbed = false
      probeTimer.restart()
    }
  }
  onPrefsChanged: {
    if (!deviceHideTimer.running && !deviceRevealTimer.running)
      root.showHiddenDevices = root.prefs.showHiddenDevices === true
    root._refreshPreview()
    const key = [root.prefs.sortKey, root.prefs.sortDescending,
      root.prefs.hiddenLast, root.prefs.foldersFirst].join("|")
    const hiddenKey = root.prefs.showHidden === true
    if (root._layoutKey !== "") {
      const prev = root._layoutKey.split("|")
      if (prev[4] !== String(hiddenKey)) {
        root._layoutKey = key + "|" + hiddenKey
        if (root.dir !== "") root._loadDir()
        return
      }
    }
    // The first prefs change after construction only establishes the
    // baseline (e.g. noteDirectory writing lastDirs during _begin); it is
    // not a sort change and must not trigger a load-all.
    if (root._layoutKey !== "" && key !== root._layoutKey.split("|").slice(0, 4).join("|")) {
      root._layoutKey = key + "|" + hiddenKey
      // Ordering is the backend's job: a fresh first page under the new
      // sort is both correct and cheaper than resorting a partial
      // client-side projection or chain-loading the rest.
      if (root.dir !== "") root._loadDir()
    }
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
    if (root.saveMode) {
      root.targetExists = false
      root._targetProbed = false
      root._kindProbed = false
      probeTimer.restart()
    }
  }
  onPathDraftChanged: {
    // A completion highlighted for the previous keystrokes must never become
    // the target of the next Enter.
    root.pathSuggestIndex = -1
    if (root.pathPopupOpen) root._loadCompletions()
  }

  function _teardown() {
    root._loadGen++
    root._streamRows = null
    root._paging = false
    root._projectedCount = 0
    root._loadRetry = false
    root._pendingSelectAll = false
    root._loadAll = false
    root._page.loading = false
    root.loading = false
    root._validating = false
    root._deleting = false
    root.propsOpen = false
    root.deleteOpen = false
    root.unlockOpen = false
    root.authOpen = false
    root.driveOpen = false
    root.newFolderOpen = false
    root._deleteTargets = []
    root._dialogKind = ""
    root._dialogReveal = 0
    probeTimer.stop()
    mediaProbeTimer.stop()
    // The presentation has ended (current is null). A host-injected
    // backend is ended by PickerHost after the queue drains, so a queued
    // follow-up does not churn the helper; a private probe instance ends
    // with the visit here.
    if (root.backend === null && root._svc.current === null) root._backend.endSession()
  }

  function _begin(req) {
    root._stopWheelScroll()
    root._back = []
    root._forward = []
    root._filterIndex = Number(req.filterIndex) || 0
    root.pathPopupOpen = false
    root._closeMenus()
    root._menuEntries = []
    root._menuTarget = null
    root._rubberActive = false
    root.propsOpen = false
    root.deleteOpen = false
    root.unlockOpen = false
    root.authOpen = false
    root.driveOpen = false
    root.newFolderOpen = false
    root.newFolderName = ""
    root._deleteTargets = []
    root._deleting = false
    root._dialogKind = ""
    root._dialogReveal = 0
    navFade.stop()
    viewFade.stop()
    root._pendingNavPath = ""
    root._pendingView = ""
    root.viewOpacity = 1
    root._columnKey = ""
    root.mediaRows = []
    root._mediaPath = ""
    root._mediaGen++
    mediaProbeTimer.stop()
    root._scrollReset = true
    root._firstPageSettled = false
    root.showHiddenDevices = root.prefs.showHiddenDevices === true
    deviceHideTimer.stop()
    deviceRevealTimer.stop()
    root._deviceRevealKeys = ({})
    root._deviceRemoveKeys = ({})
    root.sidebarWidth = root._svc.prefs.sidebarWidth
    root._colWidths = Object.assign({}, root._svc.prefs.columns)
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root._pendingSelect = null
    root.rows = []
    root._syncRowModel([], true)
    root._baseRows = []
    root._streamRows = null
    root.previewText = ""
    previewFile.path = ""
    root.notice = ""
    root.loadError = ""
    root.truncated = false
    root.freeBytes = -1
    root.fileName = String(req.name ?? "")
    root.pathText = ""
    root.targetExists = false
    root._targetProbed = false
    root._kindProbed = false
    root.replaceConfirmed = false
    root._validating = false
    root._initChoices(req.choices ?? [])
    root._layoutKey = root._sortStamp() + "|" + (root._svc.prefs.showHidden === true)
    root._backend.startSession()
    root._loadPlaces()
    root._navigate(String(req.dir ?? root._svc.home), false)
    if (root.saveMode) {
      root.pathText = root.fileName
      root.pathIsDir = false
      probeTimer.stop()
      root._probeTarget()
    } else {
      root.pathIsDir = true
    }
    Qt.callLater(root._focusView)
  }

  function _initChoices(choices) {
    const selections = {}
    for (let i = 0; i < choices.length; i++) {
      const choice = choices[i]
      const id = String(choice?.id ?? "")
      if (id === "") continue
      const options = Array.isArray(choice.options) ? choice.options : []
      const wanted = String(choice.selected ?? "")
      if (options.length === 0) {
        selections[id] = wanted === "true" ? "true" : "false"
      } else {
        let found = false
        for (let k = 0; k < options.length; k++) {
          if (String(options[k]?.id ?? "") === wanted) found = true
        }
        selections[id] = found ? wanted : String(options[0]?.id ?? "")
      }
    }
    root._choiceSelections = selections
  }

  function _focusView() {
    if (root.pathPopupOpen) {
      root.pathPopupOpen = false
      root.pathSuggestIndex = -1
    }
    if (root._presented) content.forceActiveFocus()
  }


  // ------------------------------------------------------------ navigation

  function _navigate(path, remember) {
    const home = root._svc.home
    const p = FilePickerModel.normalizePath(FilePickerModel.expandHome(String(path ?? ""), home), home)
    if (p === "") return false
    if (p === root.dir) {
      root.pathPopupOpen = false
      navFade.stop()
      root._pendingNavPath = ""
      root.viewOpacity = 1
      // Reopening the picker in the same folder still needs its listing and
      // footer path even though dir never emitted a change.
      root._syncFooter()
      root._loadDir()
      return true
    }
    if (MotionPolicy.enabled && root.dir !== "" && root._presented) {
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
    root.dir = p
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root.previewText = ""
    previewFile.path = ""
    root._mediaPath = ""
    root.mediaRows = []
    root._pendingSelect = null
    root._scrollReset = true
    root._baseRows = []
    root._streamRows = null
    root.freeBytes = -1
    root.viewOpacity = MotionPolicy.enabled ? 0 : 1
    root._loadDir()
    root._svc.noteDirectory(p)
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
    root._navigate(FilePickerModel.parentPath(root.dir), true)
  }

  // -------------------------------------------------------------- backend

  function _request(command, args, onOk, onFail, onEvent) {
    return root._backend.request(command, args, onOk, onFail, onEvent, root)
  }

  function _sortOptions() {
    return {
      foldersFirst: root.prefs.foldersFirst !== false,
      hiddenLast: root.prefs.hiddenLast === true
    }
  }

  // The backend emits folders-first name order; when the prefs ask for
  // exactly that, streamed rows are already sorted and re-sorting the
  // whole listing in JS would be pure cost.
  property string _loadSortKey: ""
  function _sortStamp() {
    // Same field order as the layout key in onPrefsChanged.
    return [root.prefs.sortKey, root.prefs.sortDescending === true,
      root.prefs.hiddenLast === true, root.prefs.foldersFirst !== false].join("|")
  }

  function _isNativeOrder() {
    return root.prefs.sortKey === "name" && root.prefs.sortDescending !== true
      && root.prefs.foldersFirst !== false && root.prefs.hiddenLast !== true
  }

  function _iconOf(row) {
    if (row.isDir) return "file-folder"
    const icon = FileIcons.extIconName(row.name)
    return icon !== "" ? icon : row.kind === "text" ? "file-code" : "file"
  }

  // One listing entry from the native backend becomes one view row. The
  // backend's kind/mime/typeLabel are authoritative; the icon glyph keeps
  // the picker's extension-based painter for continuity with the shell.
  function _makeRow(entry) {
    const row = {
      name: String(entry?.name ?? ""),
      path: String(entry?.path ?? ""),
      pathKey: String(entry?.pathKey ?? ""),
      isDir: entry?.isDir === true,
      size: Number(entry?.size) || 0,
      modified: Number(entry?.modified) || 0,
      mime: String(entry?.mime ?? ""),
      kind: String(entry?.kind ?? "file"),
      typeLabel: String(entry?.typeLabel ?? ""),
      created: Number(entry?.created) || 0,
      permissions: String(entry?.permissions ?? ""),
      octal: String(entry?.octal ?? ""),
      owner: String(entry?.owner ?? ""),
      group: String(entry?.group ?? ""),
      isSymlink: entry?.isSymlink === true,
      target: String(entry?.target ?? ""),
      hidden: entry?.hidden === true,
      stripe: 0,
      icon: ""
    }
    row.icon = root._iconOf(row)
    return row
  }

  function _rowAllowed(row) {
    if (root.folderMode && !row.isDir) return false
    if (row.isDir) return true
    if (root._loadServerSorted) return true
    if (root.portalFilters !== null)
      return FilePickerModel.portalFilterMatches(row, root.activeFilter)
    if (!FilePickerModel.nameMatchesFilter(row.name, root.activeFilter)) return false
    if (!FilePickerModel.sizeAllowed(row.size, root.request?.minSize, root.request?.maxSize)) return false
    return true
  }

  // All requests now process ordering/filtering in the native backend
  // (portal patterns verbatim; legacy internal globs pre-normalized by
  // the model into case-insensitive patterns, plus the size gate). The
  // backend-native order with no filter takes the historic fast path.
  function _serverParams() {
    let patterns = []
    if (root.portalFilters !== null) {
      patterns = Array.isArray(root.activeFilter?.patterns)
        ? root.activeFilter.patterns : []
      patterns = patterns.map(function(p) {
        return { type: Number(p?.type) === 1 ? 1 : 0, pattern: String(p?.pattern ?? "") }
      })
    } else {
      const globs = Array.isArray(root.activeFilter?.globs) ? root.activeFilter.globs : []
      const allFiles = globs.length === 1 && globs[0] === "*"
      if (!allFiles) patterns = FilePickerModel.legacyFilterPatterns(root.activeFilter)
    }
    const sortNative = root.prefs.sortKey === "name"
      && root.prefs.sortDescending !== true
      && root.prefs.foldersFirst !== false
      && root.prefs.hiddenLast !== true
    const minSize = root.portalFilters !== null ? null : FilePickerModel.finiteNumber(root.request?.minSize)
    const maxSize = root.portalFilters !== null ? null : FilePickerModel.finiteNumber(root.request?.maxSize)
    if (sortNative && patterns.length === 0 && minSize === null && maxSize === null)
      return ({})
    const params = {
      sortKey: root.prefs.sortKey,
      sortDescending: root.prefs.sortDescending === true,
      foldersFirst: root.prefs.foldersFirst !== false,
      hiddenLast: root.prefs.hiddenLast === true,
      filterPatterns: patterns
    }
    if (minSize !== null) params.minSize = minSize
    if (maxSize !== null) params.maxSize = maxSize
    return params
  }

  function _loadDir() {
    if (root.dir === "") return
    const requested = root.dir
    const generation = ++root._loadGen
    const live = () => generation === root._loadGen && root.dir === requested
      && root._svc.current !== null
    root._page = { cursor: "", snapshot: "", hasMore: false, truncated: false, loading: true }
    root._streamRows = []
    root._paging = false
    root._projectedCount = 0
    root._loadRetry = false
    root._pendingSelectAll = false
    root._loadAll = false
    root.rows = []
    root._syncRowModel([], true)
    root.loading = true
    root.loadError = ""
    if (root._scrollReset) {
      listView.contentY = 0
      listView.contentX = 0
      listGrid.contentY = 0
      listGrid.contentX = 0
      gridView.contentY = 0
      gridView.contentX = 0
    }
    root._loadAll = false
    root._pendingSelectAll = false
    const serverParams = root._serverParams()
    root._loadServerSorted = Object.keys(serverParams).length > 0
    const stream = { entries: [] }
    root._loadSortKey = root._sortStamp()
    const applyFinal = result => {
        if (!live()) return
      root._baseRows = result.streamed === true ? stream.entries
        : (result.entries ?? []).map(function(e) { return root._makeRow(e) })
      if (result.sorted !== true
          && (!root._isNativeOrder() || root._loadSortKey !== root._sortStamp()))
        root._baseRows = FilePickerModel.sortRows(root._baseRows, root.prefs.sortKey,
          root.prefs.sortDescending, root._sortOptions())
      const projectedBeforeFinal = root._projectedCount
      root._streamRows = null
      root._page = {
        cursor: String(result.cursor ?? ""), snapshot: String(result.snapshot ?? ""),
        hasMore: result.hasMore === true, truncated: result.truncated === true,
        loading: false
      }
      root.truncated = root._page.truncated
      if (typeof result.freeBytes === "number" && result.freeBytes >= 0)
        root.freeBytes = Number(result.freeBytes)
      root.dirWritable = result.writable === true
      root.loading = false
      root._firstPageSettled = true
      root._scrollReset = false
      root._project(true, projectedBeforeFinal)
      root._resolvePendingSelect()
      root.viewOpacity = 1
      if (root._page.hasMore && root._loadAll) root._loadMore()
    }
    root._request("list", Object.assign({
      replaceKey: "pickerDirectory",
      path: requested,
      showHidden: root.prefs.showHidden === true,
      stream: true,
      // Measured: a 5,000-entry first page presents ~3x faster than
      // 20,000 at 100k entries (202 ms vs 592 ms ask-to-settled in the
      // perf probe) with no loss once scrolling pages the rest in.
      limit: 5000
    }, serverParams), applyFinal, error => {
      if (!live()) return
      if (error.code === "backend-stopping") {
        // The previous visit's backend is still shutting down; the
        // restart is already requested and onReadyChanged re-runs this
        // listing against the new process instead of stranding it.
        root._loadRetry = true
        return
      }
      root._streamRows = null
      root._page.loading = false
      root.loading = false
      root.viewOpacity = 1
      if (error.code === "stale-listing") {
        root._loadDir()
        return
      }
      root._firstPageSettled = true
      root.loadError = String(error.message ?? "Could not read this folder")
      root._showNotice(root.loadError)
      // A start folder that does not exist (a portal caller can propose one)
      // must not strand the dialog: fall back to Home once.
      if (requested !== root._svc.home
          && (error.code === "not-found" || error.code === "not-directory")) {
        root._navigate(root._svc.home, false)
      }
    }, message => {
      if (!live() || !Array.isArray(message.entries)) return
      const batch = message.entries.map(function(e) { return root._makeRow(e) })
      // Batches arrive in backend order (folders first, then name). Under
      // the matching prefs that is already the sort order, so appending
      // is the whole merge; anything else goes through the shared merge.
      stream.entries = (root._loadServerSorted
        || (root._isNativeOrder() && root._loadSortKey === root._sortStamp()))
        ? stream.entries.concat(batch)
        : FilePickerModel.mergeRows(stream.entries, batch, root.prefs.sortKey,
          root.prefs.sortDescending, root._sortOptions())
      root._project(false)
    })
  }

  function _loadMore() {
    const page = root._page
    if (!page.cursor || page.loading || root.dir === "") return
    const requested = root.dir
    const generation = root._loadGen
    const live = () => generation === root._loadGen && root.dir === requested
      && root._svc.current !== null
    root._page = Object.assign({}, page, { loading: true })
    root._paging = true
    const batch = { entries: [] }
    root._request("list", Object.assign({
      replaceKey: "pickerDirectory",
      path: requested,
      showHidden: root.prefs.showHidden === true,
      stream: true,
      limit: 5000,
      cursor: page.cursor,
      snapshot: page.snapshot
    }, root._serverParams()), result => {
      if (!live()) return
      root._page = {
        cursor: String(result.cursor ?? ""), snapshot: String(result.snapshot ?? ""),
        hasMore: result.hasMore === true, truncated: result.truncated === true,
        loading: false
      }
      root.truncated = root._page.truncated
      if (result.streamed !== true && Array.isArray(result.entries)) {
        const rows = result.entries.map(function(e) { return root._makeRow(e) })
        root._baseRows = FilePickerModel.mergeRows(root._baseRows, rows, root.prefs.sortKey,
          root.prefs.sortDescending, root._sortOptions())
      }
      root._project(false)
      root._paging = false
      root._pruneSelection(root.rows)
      if (root._page.hasMore && root._loadAll) root._loadMore()
      else if (!root._page.hasMore && root._pendingSelectAll) {
        root._pendingSelectAll = false
        root._loadAll = false
        root._selectAllRowsNow()
      }
    }, error => {
      if (!live()) return
      root._paging = false
      root._page = Object.assign({}, root._page, { loading: false })
      if (error.code === "stale-listing") {
        root._loadDir()
        return
      }
      root._showNotice(String(error.message ?? "Could not load more entries"))
    }, message => {
      if (!live() || !Array.isArray(message.entries)) return
      const rows = message.entries.map(function(e) { return root._makeRow(e) })
      root._baseRows = (root._loadServerSorted
        || (root._isNativeOrder() && root._loadSortKey === root._sortStamp()))
        ? root._baseRows.concat(rows)
        : FilePickerModel.mergeRows(root._baseRows, rows, root.prefs.sortKey,
          root.prefs.sortDescending, root._sortOptions())
      root._project(false)
    })
  }

  // Refresh picker membership from the listing, including its paging and
  // projection. In-place patches update facts on existing rows.
  function _directoryChanged(payload) {
    if (payload.path !== root.dir || root._svc.current === null) return
    if (!Array.isArray(payload.entries) || (payload.removed?.length ?? 0) > 0
        || root._streamRows !== null) {
      reloadTimer.generation = root._loadGen
      reloadTimer.restart()
      return
    }
    const updates = new Map()
    for (let i = 0; i < payload.entries.length; i++) {
      const entry = payload.entries[i]
      updates.set(String(entry?.pathKey ?? "") !== "" ? String(entry.pathKey) : String(entry?.path ?? ""), entry)
    }
    const patched = []
    for (let i = 0; i < root._baseRows.length; i++) {
      const row = root._baseRows[i]
      const key = row.pathKey !== "" ? row.pathKey : row.path
      const update = updates.get(key)
      if (update === undefined) continue
      const fresh = root._makeRow(update)
      fresh.stripe = row.stripe
      patched.push({ index: i, row: fresh })
      updates.delete(key)
    }
    if (patched.length === 0 || updates.size > 0) {
      reloadTimer.generation = root._loadGen
      reloadTimer.restart()
      return
    }
    for (const update of patched) root._baseRows[update.index] = update.row
    root._baseRows = FilePickerModel.sortRows(root._baseRows, root.prefs.sortKey,
      root.prefs.sortDescending, root._sortOptions())
    root._project(true)
    root._refreshPreview()
  }

  function _project(updateRoles, hintOverride) {
    const source = root._streamRows !== null ? root._streamRows : root._baseRows
    if (!Array.isArray(source)) return
    const streaming = (root._streamRows !== null || root._paging) && updateRoles !== true
    if (streaming) {
      // Append-only: filter and stripe just the new tail, then sync the
      // model from the previously projected count. The full rebuild below
      // still runs for settled projections (sort/filter/watcher changes).
      const before = root.rows.length
      const next = root.rows.slice()
      for (let i = root._projectedCount; i < source.length; i++) {
        const row = source[i]
        if (!root._rowAllowed(row)) continue
        row.stripe = next.length % 2
        next.push(row)
      }
      root._projectedCount = source.length
      root.rows = next
      root._syncRowModel(next, false, before)
      return
    }
    const next = []
    for (let i = 0; i < source.length; i++) {
      const row = source[i]
      if (!root._rowAllowed(row)) continue
      row.stripe = next.length % 2
      next.push(row)
    }
    const hint = hintOverride !== undefined ? Math.max(0, Number(hintOverride) || 0)
      : ((root._streamRows !== null || root._paging) ? root._projectedCount : 0)
    root._projectedCount = source.length
    root.rows = next
    root._syncRowModel(next, updateRoles === true, hint)
    if (root._streamRows === null && !root._paging) root._pruneSelection(next)
  }

  function _pruneSelection(rows) {
    if (root.selectedPaths.length === 0) return
    const alive = Object.create(null)
    for (let i = 0; i < rows.length; i++) alive[rows[i].path] = true
    const kept = root.selectedPaths.filter(function(p) { return alive[p] === true })
    if (kept.length !== root.selectedPaths.length) {
      root.selectedPaths = kept
      if (!alive[root.selectedPath]) root.selectedPath = kept.length > 0 ? kept[kept.length - 1] : ""
    }
  }

  // Diff `rows` against the view model and apply only the changed slice.
  // Paths are the structural identity, so surviving rows keep their
  // delegates. Role updates run only on settled projections: streamed
  // batches append rows whose roles were minted with the row, and comparing
  // every role of every painted row per batch is the cost the streaming
  // merge exists to avoid.
  function _syncRowModel(next, updateRoles, knownPrefix) {
    const out = Array.isArray(next) ? next : []
    const count = viewModel.count
    let prefix = 0
    const hint = Number(knownPrefix) || 0
    if (hint > 0 && hint <= out.length && hint <= count
        && String(viewModel.get(hint - 1).path ?? "") === String(out[hint - 1].path ?? "")) {
      // Append-only sync: everything before the hint already matches, by
      // construction of the incremental projection. One boundary check
      // guards the assumption; a mismatch falls back to the full scan.
      prefix = hint
    }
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
    if (!updateRoles) return
    const keys = ["name", "path", "pathKey", "isDir", "size", "modified", "mime",
      "kind", "typeLabel", "created", "permissions", "octal", "owner", "group",
      "isSymlink", "target", "icon", "hidden", "stripe"]
    // Rows before the structural prefix kept their path and index; their
    // roles only change when the caller forces a full pass (watcher
    // patches, sort/filter rebuilds), which passes hint 0.
    const roleStart = hint > 0 ? prefix : 0
    for (let i = roleStart; i < viewModel.count; i++) {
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

  function _viewPathAt(index) {
    if (index < 0 || index >= viewModel.count) return ""
    const row = viewModel.get(index)
    return row ? String(row.path ?? "") : ""
  }

  function _statEntry(entry, onDone) {
    const args = {}
    if (entry !== null && typeof entry === "object") {
      if (String(entry.pathKey ?? "") !== "") args.pathKey = String(entry.pathKey)
      else args.path = String(entry.path ?? "")
    } else {
      args.path = String(entry ?? "")
    }
    if (String(args.path ?? "") === "" && String(args.pathKey ?? "") === "") {
      onDone(null, { code: "not-found", message: "This path does not exist" })
      return
    }
    root._request("stat", Object.assign({ countChildren: false }, args),
      result => onDone(result, null),
      error => onDone(null, error))
  }

  function _loadPlaces() {
    if (root._svc.current === null) return
    root._loadNetworks()
    root._request("locations", {}, result => {
      if (root._svc.current === null) return
      if (Array.isArray(result.places) && result.places.length > 0)
        root._placesBackend = result.places
    }, () => {})
    root._request("places", {}, result => {
      if (root._svc.current === null) return
      if (Array.isArray(result.devices)) {
        root._devicesBackend = result.devices
        root._devicesLoaded = true
      }
    }, () => {})
  }

  readonly property var orderedDevices: {
    const order = Array.isArray(root.prefs.deviceOrder) ? root.prefs.deviceOrder : []
    const rank = {}
    for (let i = 0; i < order.length; i++) rank[order[i]] = i
    const indexed = root._devicesBackend.map((device, index) => ({
      device: device,
      index: index,
      key: root._deviceKey(device)
    }))
    indexed.sort((a, b) => {
      const ra = rank[a.key] === undefined ? 1000000 : rank[a.key]
      const rb = rank[b.key] === undefined ? 1000000 : rank[b.key]
      return ra === rb ? a.index - b.index : ra - rb
    })
    return indexed.map(entry => entry.device)
  }
  readonly property var fixedDevices: {
    const out = []
    for (let i = 0; i < root.orderedDevices.length; i++) {
      const device = root.orderedDevices[i]
      if (!device) continue
      if (device.removable === true || root._portableRow(device)) continue
      if (root._deviceHidden(device) && !root.showHiddenDevices) continue
      out.push(device)
    }
    return out
  }
  readonly property var removableDevices: {
    const out = []
    for (let i = 0; i < root.orderedDevices.length; i++) {
      const device = root.orderedDevices[i]
      if (!device) continue
      if (device.removable !== true || root._portableRow(device)) continue
      if (root._deviceHidden(device) && !root.showHiddenDevices) continue
      out.push(device)
    }
    const portable = root.portableDevices
    for (let i = 0; i < portable.length; i++) {
      if (root._deviceHidden(portable[i]) && !root.showHiddenDevices) continue
      out.push(portable[i])
    }
    return out
  }
  readonly property int hiddenDeviceCount: root.hiddenDeviceKeys.length

  property var _networkConnected: []
  property var _networkDiscovered: []
  property bool _networkAvailable: false
  property var _networkSchemes: []
  property bool _networkLoaded: false
  property var _networkUsage: ({})
  property string _networkUsageSignature: ""
  property bool _networkUsagePending: false
  property string _networkBusyKey: ""

  function _listOf(value) {
    const out = []
    if (value === null || value === undefined || typeof value !== "object") return out
    const count = Number(value.length)
    if (!Number.isFinite(count) || count < 0) return out
    for (let i = 0; i < count; i++) out.push(value[i])
    return out
  }

  function _networkUriKey(uri) {
    return NetworkDrives.uriKey(uri)
  }

  function _networkScheme(uri) {
    return NetworkDrives.schemeOf(uri)
  }

  function _networkUsername(uri) {
    return NetworkDrives.usernameFromUri(uri)
  }

  function _locationName(uri) {
    return NetworkDrives.locationName(uri)
  }

  function _portableRow(row) {
    return NetworkDrives.portableRow(row)
  }

  readonly property var allNetworkRows: NetworkDrives.mergeRows(
    root._listOf(root._svc.savedNetworks),
    root._networkConnected, root._networkDiscovered,
    function(uri) { return root._locationName(uri) })

  readonly property var networkRows:
    root.allNetworkRows.filter(function(row) { return !root._portableRow(row) })

  readonly property var portableDevices:
    root.allNetworkRows.filter(function(row) { return root._portableRow(row) }).map(function(row) {
      return Object.assign({}, row, { removable: true, portable: true,
        path: String(row.uri ?? row.path ?? ""), device: String(row.uri ?? "") })
    })

  function _loadNetworks(onDone) {
    root._request("networks", {}, result => {
      root._networkAvailable = result.available === true
      root._networkConnected = Array.isArray(result.connected) ? result.connected : []
      root._networkDiscovered = Array.isArray(result.discovered) ? result.discovered : []
      root._networkSchemes = Array.isArray(result.schemes) ? result.schemes : []
      root._networkLoaded = true
      root._refreshNetworkUsage()
      if (typeof onDone === "function") onDone()
    }, () => {
      root._networkAvailable = false
      root._networkConnected = []
      root._networkDiscovered = []
      root._networkLoaded = true
      if (typeof onDone === "function") onDone()
    })
  }

  function _refreshNetworkUsage() {
    if (root._networkUsagePending) return
    const uris = []
    const mounted = {}
    const rows = root.allNetworkRows
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].mounted !== true) continue
      const key = root._networkUriKey(rows[i].uri)
      if (key === "" || mounted[key] === true) continue
      mounted[key] = true
      uris.push(String(rows[i].uri))
    }
    const signature = uris.join("\n")
    if (signature === root._networkUsageSignature) return
    root._networkUsageSignature = signature
    if (uris.length === 0) {
      if (Object.keys(root._networkUsage).length > 0) root._networkUsage = ({})
      return
    }
    root._networkUsagePending = true
    root._request("networkUsage", { uris: uris }, result => {
      root._networkUsagePending = false
      const next = {}
      const usage = Array.isArray(result.usage) ? result.usage : []
      for (const item of usage) {
        const key = root._networkUriKey(item.uri)
        if (key !== "") next[key] = item
      }
      root._networkUsage = next
    }, () => {
      root._networkUsagePending = false
      root._networkUsage = ({})
    })
  }

  function _networkUsageRatio(row) {
    const usage = root._networkUsage[root._networkUriKey(row?.uri)] ?? null
    if (usage === null) return -1
    const total = Number(usage.totalBytes)
    const free = Number(usage.freeBytes)
    if (!(total > 0) || !(free >= 0) || free > total) return -1
    return (total - free) / total
  }

  function _networkRowIcon(row) {
    if (row?.smartphone === true) return "smartphone"
    if (String(row?.icon ?? "") === "camera") return "camera"
    return "link"
  }

  function _activateNetwork(row) {
    if (!row || !root._networkAvailable) {
      if (!root._networkAvailable) root._showNotice("Networks are unavailable")
      return
    }
    const fuse = String(row.fusePath ?? "")
    if (row.mounted === true && fuse.startsWith("/")) {
      root._navigate(fuse, true)
      return
    }
    root._connectNetwork(row, String(row.username ?? ""), "")
  }

  function _connectNetwork(row, username, password) {
    const uri = String(row?.uri ?? "")
    if (uri === "") return
    const key = root._networkUriKey(uri)
    root._networkBusyKey = key
    root._request("list", {
      path: uri,
      username: String(username ?? ""),
      password: String(password ?? ""),
      showHidden: true,
      stream: false,
      limit: 5
    }, () => {
      root._loadNetworks(() => {
        root._networkBusyKey = ""
        root.authOpen = false
        let fuse = ""
        const rows = root.allNetworkRows
        for (let i = 0; i < rows.length; i++) {
          if (root._networkUriKey(rows[i].uri) === key && rows[i].mounted === true)
            fuse = String(rows[i].fusePath ?? "")
        }
        if (fuse.startsWith("/")) root._navigate(fuse, true)
        else root._showNotice("Connected, but its local mount did not appear")
      })
    }, error => {
      root._networkBusyKey = ""
      if (error?.code === "auth-required") {
        root._authRow = row
        root._authUsername = String(username ?? "") !== "" ? String(username)
          : (String(row.username ?? "") !== "" ? String(row.username) : root._networkUsername(uri))
        root._authSecret = String(password ?? "")
        root.authOpen = true
        Qt.callLater(function() {
          if (authPasswordBox.visible) authPasswordBox.input.forceActiveFocus()
        })
      } else {
        root._showNotice(String(error?.message ?? "Could not connect"))
      }
    })
  }

  property bool authOpen: false
  property var _authRow: null
  property string _authUsername: ""
  property string _authSecret: ""

  property string _deviceBusyKey: ""
  property string _recentMountDevice: ""

  function _deviceKey(device) {
    return String(device?.device ?? device?.path ?? "")
  }

  // Hidden devices are remembered across visits, so they need an identity
  // that survives /dev/sdX renaming and the different row facts after a
  // mount. The backend publishes a stable id for block devices and the URI
  // for GVfs devices; the old path remains an alias for older preferences.
  function _deviceIdentity(device) {
    const id = String(device?.id ?? "").trim()
    return id !== "" ? id : root._deviceKey(device)
  }

  function _deviceAliases(device) {
    const out = []
    const add = value => {
      const text = String(value ?? "").trim()
      if (text !== "" && out.indexOf(text) < 0) out.push(text)
    }
    add(root._deviceIdentity(device))
    add(root._deviceKey(device))
    add(device?.uri)
    add(device?.path)
    return out
  }

  function _reorderDeviceKeys(keys, from, to) {
    if (!Array.isArray(keys) || from < 0 || to < 0
        || from >= keys.length || to >= keys.length || from === to)
      return keys
    const next = keys.slice()
    const moved = next.splice(from, 1)[0]
    next.splice(to, 0, moved)
    return next
  }

  function _moveDevice(devices, from, to) {
    if (!Array.isArray(devices) || from < 0 || to < 0
        || from >= devices.length || to >= devices.length || from === to)
      return
    const keys = root.orderedDevices.map(device => root._deviceKey(device))
    const fromAt = keys.indexOf(root._deviceKey(devices[from]))
    const toAt = keys.indexOf(root._deviceKey(devices[to]))
    if (fromAt < 0 || toAt < 0) return
    const next = root._reorderDeviceKeys(keys, fromAt, toAt)
    root._svc.setPref("deviceOrder", next)
  }

  function _deviceHidden(device) {
    const aliases = root._deviceAliases(device)
    for (let i = 0; i < aliases.length; i++) {
      if (root.hiddenDeviceKeys.indexOf(aliases[i]) >= 0) return true
    }
    return false
  }

  function _setShowHiddenDrives(value) {
    const shown = value === true
    root.showHiddenDevices = shown
    root._svc.setPref("showHiddenDevices", shown)
  }

  function _toggleHiddenDrives() {
    const show = !root.showHiddenDevices
    if (!MotionPolicy.enabled) {
      root._setShowHiddenDrives(show)
      return
    }
    const affected = {}
    for (let i = 0; i < root.orderedDevices.length; i++) {
      const device = root.orderedDevices[i]
      if (root._deviceHidden(device)) affected[root._deviceKey(device)] = true
    }
    deviceRevealTimer.stop()
    deviceHideTimer.stop()
    root._deviceRemoveKeys = ({})
    root._deviceRevealKeys = ({})
    if (show) {
      root._deviceRevealKeys = affected
      root._setShowHiddenDrives(true)
      deviceRevealTimer.restart()
    } else {
      root._deviceRemoveKeys = affected
      deviceHideTimer.restart()
    }
  }

  function _setDeviceHidden(device, hidden) {
    if (!device) return
    const identity = root._deviceIdentity(device)
    if (identity === "") return
    const aliases = root._deviceAliases(device)
    const before = root.hiddenDeviceKeys
    let next = before.filter(key => aliases.indexOf(key) < 0)
    if (hidden === true) next.push(identity)
    if (next.length === before.length && next.every((key, i) => key === before[i]))
      return
    root._svc.setPref("hiddenDevices", next)
  }

  function _deviceLabel(device) {
    if (device?.portable === true) return String(device.label ?? "")
    const label = String(device?.label ?? "")
    const name = String(device?.name ?? "")
    const fs = String(device?.fstype ?? "")
    const size = Number(device?.sizeBytes) > 0 ? FilePickerModel.formatSize(Number(device.sizeBytes)) : ""
    if (device?.mounted === false && name !== "" && label === name && fs !== "")
      return [size, fs, "volume"].filter(function(part) { return part !== "" }).join(" ")
    return label !== "" ? label : name
  }

  function _deviceUsageRatio(device) {
    if (!device) return -1
    // A portable transport is a mount with a URI, not a block device: its
    // capacity arrives through the same GIO query as a network mount.
    if (device.portable === true || root._portableRow(device))
      return root._networkUsageRatio(device)
    if (device.mounted === false) return -1
    const free = Number(device.freeBytes)
    const total = Number(device.totalBytes)
    if (!(total > 0) || free < 0) return -1
    return Math.max(0, Math.min(1, 1 - free / total))
  }

  function _deviceTipLines(device) {
    if (!device) return []
    if (device.portable === true) {
      const lines = [{
        icon: device.smartphone === true ? "smartphone" : "camera",
        text: String(device.fstype ?? "").toUpperCase() !== ""
          ? String(device.fstype).toUpperCase() + " portable device"
          : "Portable device"
      }]
      if (String(device.uri ?? "") !== "")
        lines.push({ icon: "file-network", text: String(device.uri) })
      return lines
    }
    if (device.mounted === false)
      return [device.locked === true
        ? { icon: "lock", text: "Click to unlock" }
        : { icon: "hard-drive", text: "Click to mount" }]
    const lines = [{
      icon: "hard-drive",
      text: String(device.path ?? device.mountPath ?? "")
    }]
    const free = Number(device.freeBytes)
    const total = Number(device.totalBytes)
    if (free >= 0 && total > 0)
      lines.push({ icon: "chart", text: FilePickerModel.formatSize(free) + " / "
        + FilePickerModel.formatSize(total) + " free" })
    return lines
  }

  function _devicePortable(device) {
    return device?.portable === true || root._portableRow(device)
  }

  function _activateDevice(device) {
    if (!device) return
    if (root._devicePortable(device)) {
      root._activateNetwork(device)
      return
    }
    if (device.mounted === false) {
      if (device.locked === true) root._promptUnlock(device)
      else root._mountDevice(device)
      return
    }
    const path = String(device.path ?? device.mountPath ?? "")
    if (path !== "") root._navigate(path, true)
  }

  function _mountDevice(device) {
    if (!device || device.mounted !== false) return
    if (device.locked === true) {
      root._promptUnlock(device)
      return
    }
    if (root._deviceBusyKey !== "") return
    root._deviceBusyKey = root._deviceKey(device)
    root._request("mount", {
      device: String(device.device ?? ""),
      gvfs: device.gvfs === true
    }, result => {
      const path = String(result.path ?? result.mountPath ?? "")
      root._recentMountDevice = String(device.device ?? "")
      recentMountTimer.restart()
      root._deviceBusyKey = ""
      root._loadPlaces()
      if (path !== "") root._navigate(path, true)
    }, error => {
      root._deviceBusyKey = ""
      root._showNotice(String(error.message ?? "Could not mount the volume"))
    })
  }

  function _unmountDevice(device) {
    if (!device || device.mounted === false || device.system === true) return
    if (root._deviceBusyKey !== "") return
    const mountPath = String(device.path ?? "")
    const inside = mountPath !== ""
      && (root.dir === mountPath || root.dir.startsWith(mountPath + "/"))
    root._deviceBusyKey = root._deviceKey(device)
    root._request("unmount", {
      device: String(device.device ?? ""),
      gvfs: device.gvfs === true
    }, () => {
      root._deviceBusyKey = ""
      root._loadPlaces()
      if (inside) root._navigate(root._svc.home, true)
    }, error => {
      root._deviceBusyKey = ""
      root._showNotice(String(error.message ?? "Could not unmount the volume"))
    })
  }

  function _promptUnlock(device) {
    root._unlockTarget = device
    root._unlockSecret = ""
    root.unlockOpen = true
    Qt.callLater(function() {
      if (unlockBox.visible) unlockBox.input.forceActiveFocus()
    })
  }

  function _submitUnlock(secret) {
    const device = root._unlockTarget
    const value = String(secret ?? "")
    if (!device || value === "") return
    root._deviceBusyKey = root._deviceKey(device)
    root._request("unlock", {
      device: String(device.device ?? ""),
      secret: value
    }, result => {
      const path = String(result.path ?? result.mountPath ?? "")
      root._recentMountDevice = String(device.device ?? "")
      recentMountTimer.restart()
      root._deviceBusyKey = ""
      root.unlockOpen = false
      root._unlockTarget = null
      root._loadPlaces()
      if (path !== "") root._navigate(path, true)
    }, error => {
      root._deviceBusyKey = ""
      root._showNotice(String(error.message ?? "Could not unlock the volume"))
    })
  }

  property bool unlockOpen: false
  property string _unlockSecret: ""
  property var _unlockTarget: null

  property Timer _recentMountTimer: Timer {
    id: recentMountTimer
    interval: 1500
    onTriggered: root._recentMountDevice = ""
  }

  // Visible bookmark indexes map onto the full GTK list (the picker hides
  // bookmarks that duplicate Places rows), mirroring the File Manager's
  // _moveBookmark mapping.
  function _moveVisibleBookmark(from, to) {
    const rows = root.bookmarkedRows
    if (!Number.isFinite(from) || !Number.isFinite(to)
        || from < 0 || to < 0 || from >= rows.length || to >= rows.length)
      return
    if (from === to) return
    const fromPath = FilePickerModel.normalizePath(String(rows[from]?.path ?? ""))
    const toPath = FilePickerModel.normalizePath(String(rows[to]?.path ?? ""))
    let fullFrom = -1
    let fullTo = -1
    for (let i = 0; i < root._svc.bookmarks.length; i++) {
      const bookmark = root._svc.bookmarks[i]
      if (bookmark.local !== true) continue
      const path = FilePickerModel.normalizePath(String(bookmark.path ?? ""))
      if (path === fromPath) fullFrom = i
      if (path === toPath) fullTo = i
    }
    if (fullFrom < 0 || fullTo < 0) return
    root._svc.moveBookmark(fullFrom, fullTo)
  }

  readonly property var places: {
    const out = []
    const seen = {}
    for (let i = 0; i < root._placesBackend.length; i++) {
      const row = root._placesBackend[i]
      const path = FilePickerModel.normalizePath(String(row?.path ?? ""))
      if (path === "" || seen[path] === true) continue
      seen[path] = true
      out.push({ label: String(row.label ?? FilePickerModel.basename(path)), path: path,
        icon: String(row.icon ?? "file-folder") })
    }
    return out
  }

  readonly property var bookmarkedRows: {
    const out = []
    const placePaths = {}
    for (let p = 0; p < root.places.length; p++)
      placePaths[FilePickerModel.normalizePath(root.places[p].path)] = true
    const seen = {}
    const list = root._svc.bookmarks
    for (let i = 0; i < list.length; i++) {
      if (list[i].local !== true || list[i].path === "") continue
      const p = FilePickerModel.normalizePath(list[i].path)
      if (placePaths[p] === true || seen[p] === true) continue
      seen[p] = true
      out.push(list[i])
    }
    return out
  }

  // ------------------------------------------------------------- selection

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
      root.pathText = row.name
    }
  }

  function _reveal(index) {
    if (root.prefs.view === "icons") gridView.positionViewAtIndex(index, GridView.Contain)
    else if (root.prefs.view === "list") listGrid.positionViewAtIndex(index, GridView.Contain)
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
      root.pathText = row.name
      return
    }
    root._selectIndex(root.rows.indexOf(row), 0, true)
    root._acceptSelection()
  }

  function _step(delta) {
    if (root.rows.length === 0) return
    // Up/Down walk one visual row: in the icon grid that is a whole
    // row stride, in List (column flow) and Details it is one entry.
    const stride = root.prefs.view === "icons" ? root._gridColumns() : 1
    root._moveSelection(delta * stride)
  }

  // Left/Right walk one visual column: in List that is a whole
  // top-to-bottom column; elsewhere one entry.
  function _horizontalStep(delta) {
    if (root.rows.length === 0) return
    const stride = root.prefs.view === "list" ? root._listRowsPerColumn() : 1
    root._moveSelection(delta * stride)
  }

  function _moveSelection(delta) {
    if (root.rows.length === 0) return
    let at = -1
    for (let i = 0; i < root.rows.length; i++) {
      if (root.rows[i].path === root.selectedPath) {
        at = i
        break
      }
    }
    // With no current row, Down selects the first entry and Up the last.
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

  function _rowForPath(path) {
    for (let i = 0; i < root.rows.length; i++) {
      if (root.rows[i].path === path) return root.rows[i]
    }
    return null
  }

  function _clearSelection() {
    root.selectedPath = ""
    root.selectedPaths = []
    root.anchorIndex = -1
    root.anchorPath = ""
    root.previewText = ""
  }

  // ------------------------------------------------------------- accepting

  function _saveTarget(raw) {
    const text = String(raw ?? "").trim()
    if (text === "") return ""
    const expanded = FilePickerModel.expandHome(text, root._svc.home)
    const absolute = FilePickerModel.isAbsolutePath(expanded)
      ? expanded : FilePickerModel.joinPath(root.dir, expanded)
    return FilePickerModel.normalizePath(absolute, root.dir)
  }

  function _acceptSelection() {
    if (root._validating || root._svc.current === null) return
    if (root.folderMode) {
      const selected = root.selectedRow
      const target = selected !== null && selected.isDir ? selected : null
      const path = target !== null ? target.path : root.dir
      if (path === "") return
      root._validatePaths([target !== null ? target : { path: path, pathKey: "" }],
        [true], path)
      return
    }
    if (root.saveMode) {
      root._acceptTarget(root.pathText)
      return
    }
    const files = root._selectedFiles()
    if (files.length > 0) {
      const entries = files.map(function(p) { return root._rowForPath(p) })
      root._validatePaths(entries, files.map(function() { return false }), null)
      return
    }
    if (root.selectedRow !== null && root.selectedRow.isDir)
      root._navigate(root.selectedRow.path, true)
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
    // Final stat gate: the parent must still be a folder and the target
    // must not have become one since the probe ran. Nothing is created,
    // truncated or overwritten here; the caller owns the write that the
    // portal grants it.
    root._validating = true
    const parent = FilePickerModel.parentPath(target)
    root._statEntry({ path: parent, pathKey: "" }, (parentFacts, parentError) => {
      if (root._svc.current === null) {
        root._validating = false
        return
      }
      if (parentError !== null || parentFacts?.isDir !== true) {
        root._validating = false
        root._showNotice("That folder is not available")
        root._probeTarget()
        return
      }
      const row = root._rowForPath(target)
      root._statEntry(row !== null ? row : { path: target, pathKey: "" },
        (facts, error) => {
          root._validating = false
          if (root._svc.current === null) return
          if (error === null && facts !== null && facts.isDir === true) {
            root.replaceConfirmed = false
            root.targetExists = true
            root.pathIsDir = true
            root._showNotice("That is a folder. Choose a file name.")
            return
          }
          if (error !== null && error.code !== "not-found") {
            // An inconclusive probe must not settle as a save.
            root._probeTarget()
            return
          }
          const key = row !== null ? String(row.pathKey ?? "") : ""
          root._finishPaths([target], [key])
        })
    })
  }

  function _validatePaths(entries, expectDirs, folderPath) {
    const paths = []
    const keys = []
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i]
      if (entry === null || entry === undefined) continue
      paths.push(String(entry.path ?? ""))
      keys.push(String(entry.pathKey ?? ""))
    }
    if (paths.length === 0) return
    root._validating = true
    let pending = paths.length
    let failed = false
    const settleOne = (facts, error, i) => {
      if (root._svc.current === null) {
        root._validating = false
        return
      }
      const wantDir = expectDirs[i] === true
      if (error !== null || facts === null || (facts.isDir === true) !== wantDir)
        failed = true
      if (--pending > 0) return
      root._validating = false
      if (failed) {
        root._showNotice("The selection changed. Choose again.")
        root._loadDir()
        return
      }
      root._finishPaths(folderPath !== null ? [folderPath] : paths,
        folderPath !== null ? [keys[0] ?? ""] : keys)
    }
    for (let i = 0; i < entries.length; i++)
      root._statEntry(entries[i], (facts, error) => settleOne(facts, error, i))
  }

  function _finishPaths(paths, pathKeys) {
    root._svc.finish(paths, {
      pathKeys: pathKeys ?? [],
      choices: Object.assign({}, root._choiceSelections),
      filterIndex: root.filterIndex,
      writable: true
    })
  }

  function _syncFooter() {
    if (root.request === null) return
    if (root.saveMode) {
      // The footer names the file, not its absolute path: the top bar
      // already shows the current folder, and the save target resolves
      // relative names against that folder.
      root.pathText = root.fileName
      return
    }
    // Read the row directly: selectedRow's binding can still be stale while
    // selectedPathChanged is being delivered.
    const row = root._rowForPath(root.selectedPath)
    root.pathText = row !== null ? String(row.name ?? "") : ""
    root.pathIsDir = row !== null ? row.isDir === true : true
    root._kindProbed = true
    root._targetProbed = true
  }

  function _resolvePendingSelect() {
    if (root._pendingSelect === null) return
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

  function _pathAccepted(raw) {
    const text = String(raw ?? "").trim()
    if (text === "") return
    if (root.saveMode) {
      root._acceptTarget(text)
      return
    }
    const expanded = FilePickerModel.expandHome(text, root._svc.home)
    const p = FilePickerModel.normalizePath(expanded, root.dir)
    if (p === "") return
    if (p === root.dir) return
    const selected = root.selectedRow
    if (selected !== null && selected.path === p) {
      root._activateRow(selected)
      return
    }
    const parent = FilePickerModel.parentPath(p)
    root._pendingSelect = p
    if (parent !== root.dir) root._navigate(parent, true)
    else root._resolvePendingSelect()
  }

  function _showNotice(message) {
    root.notice = String(message ?? "")
    if (root.notice !== "") noticeTimer.restart()
  }

  function _probeTarget() {
    if (!root.saveMode || root._svc.current === null) return
    const target = root._saveTarget(root.pathText)
    if (target === "" || target === root.dir) {
      root._targetProbed = true
      root._kindProbed = true
      root.pathIsDir = target === root.dir
      root.targetExists = false
      return
    }
    const generation = root._loadGen
    root._statEntry({ path: target, pathKey: "" }, (facts, error) => {
      if (root._svc.current === null) return
      if (generation !== root._loadGen) {
        // The listing reloaded while the probe ran (for example when the
        // saved preferences landed, or the folder changed). The reply is
        // stale: probe the current target again instead of leaving Save
        // disabled with no pending probe.
        probeTimer.restart()
        return
      }
      // A name or folder change reset the probe state and rescheduled it.
      if (root._saveTarget(root.pathText) !== target) return
      root._targetProbed = true
      root._kindProbed = true
      if (error === null && facts !== null) {
        root.targetExists = true
        root.pathIsDir = facts.isDir === true
      } else {
        root.targetExists = false
        root.pathIsDir = false
      }
    })
  }

  // --------------------------------------------------------------- preview

  function _isText(row) {
    if (!row || row.isDir || row.size > 1048576) return false
    return row.kind === "text"
  }

  function _refreshPreview() {
    const row = root.selectedRow
    root.previewText = ""
    root.mediaRows = []
    root._mediaGen++
    mediaProbeTimer.stop()
    if (root._svc.prefs.preview !== true || row === null) {
      root._mediaPath = ""
      previewFile.path = ""
      return
    }
    if (root._isText(row)) previewFile.path = row.path
    else previewFile.path = ""
    if (row.kind === "audio" || row.kind === "video") {
      root._mediaPath = row.path
      mediaProbeTimer.restart()
    } else {
      root._mediaPath = ""
    }
  }

  function _loadMediaInfo() {
    const path = root._mediaPath
    const row = root.selectedRow
    if (path === "" || row === null || row.path !== path) return
    const generation = ++root._mediaGen
    const live = () => generation === root._mediaGen
      && root.selectedRow !== null && root.selectedRow.path === path
    const args = String(row.pathKey ?? "") !== "" ? { pathKey: String(row.pathKey) } : { path: path }
    root._request("mediaInfo", Object.assign({ replaceKey: "pickerPreview" }, args),
      result => {
        if (!live()) return
        root.mediaRows = root._mediaRowsFromInfo(result.media)
      }, () => {
        if (live()) root.mediaRows = []
      })
  }

  function _mediaRowsFromInfo(info) {
    if (info === null || typeof info !== "object") return []
    const rows = []
    const add = (icon, label, value) => {
      const text = String(value ?? "").trim()
      if (text !== "") rows.push({ icon: icon, label: label, value: text })
    }
    const durationMs = Number(info.durationMs) || 0
    let duration = ""
    if (durationMs > 0) {
      const seconds = Math.round(durationMs / 1000)
      const h = Math.floor(seconds / 3600)
      const m = Math.floor((seconds % 3600) / 60)
      const s = seconds % 60
      duration = h > 0 ? h + ":" + String(m).padStart(2, "0") + ":" + String(s).padStart(2, "0")
        : m + ":" + String(s).padStart(2, "0")
    }
    const width = Number(info.width) || 0
    const height = Number(info.height) || 0
    if (width > 0 && height > 0)
      add("frame", "Resolution", Math.round(width) + " x " + Math.round(height))
    add("clock", "Duration", duration)
    add("clapperboard", "Video", info.video)
    add("headphones", "Audio", info.audio)
    const channels = Number(info.channels) || 0
    if (channels > 0) add("headset", "Channels", channels + " ch")
    const rate = Number(info.sampleRate) || 0
    if (rate > 0) add("chart", "Sample rate", Math.round(rate / 100) / 10 + " kHz")
    const bitrate = Number(info.bitRate) || 0
    if (bitrate > 0) add("gauge", "Bitrate", Math.round(bitrate / 1000) + " kbps")
    if (rows.length === 0) add("file", "Format", info.format ?? info.container)
    return rows.slice(0, 6)
  }

  function _previewLanded() {
    const row = root.selectedRow
    if (row === null || row.path !== previewFile.path) return
    const text = String(previewFile.text() ?? "")
    root.previewText = text.slice(0, 6000)
  }

  // ------------------------------------------------------------ view prefs

  function _viewLabel(view) {
    return view === "icons" ? "Icons" : view === "list" ? "List" : "Details"
  }

  function _viewIcon(view) {
    return view === "icons" ? "grid" : view === "list" ? "rows-3" : "list"
  }

  // One toolbar button walks the three projections forward; a right click
  // walks the same ring backwards instead of opening a menu.
  function _cycleView(delta) {
    const order = ["icons", "list", "details"]
    const at = Math.max(0, order.indexOf(String(root.prefs.view)))
    const next = order[(at + delta + order.length) % order.length]
    root._setView(next)
  }

  function _setView(view) {
    if (!["icons", "list", "details"].includes(String(view))
        || String(view) === root.prefs.view) return
    const next = String(view)
    root._stopWheelScroll()
    viewFade.stop()
    root._pendingView = ""
    if (!MotionPolicy.enabled || !root._presented) {
      root.viewOpacity = 1
      root._svc.setPref("view", next)
      return
    }
    root._pendingView = next
    root.viewOpacity = 0
    viewFade.restart()
  }

  function _toggleHidden() {
    root._svc.setPref("showHidden", root._svc.prefs.showHidden !== true)
  }

  function _setFilter(index) {
    root._focusView()
    root._filterIndex = index
    root._clearSelection()
    // Filtering happens in the backend before paging, so a fresh first
    // page is already globally correct for the new filter (portal
    // patterns verbatim, legacy globs pre-normalized by the model).
    root._loadDir()
    root._syncFooter()
  }

  // Select All must cover every matching entry, not just the loaded
  // pages: chain-load the rest first when more pages exist.
  function _selectAllRows() {
    if (!root.multiple) return
    if (root._page.hasMore && !root._page.loading) {
      root._pendingSelectAll = true
      root._loadAll = true
      root._loadMore()
      return
    }
    root._selectAllRowsNow()
  }

  function _selectAllRowsNow() {
    const next = []
    for (let i = 0; i < root.rows.length; i++) next.push(root.rows[i].path)
    root.selectedPaths = next
    // Keep the focus and range anchor coherent with the new selection;
    // otherwise Shift-click after Ctrl+A extended from a stale row.
    root.selectedPath = next.length > 0 ? next[next.length - 1] : ""
    root.anchorIndex = next.length > 0 ? 0 : -1
    root.anchorPath = next.length > 0 ? next[0] : ""
    root._refreshPreview()
    root._syncFooter()
  }

  function _setSort(key) {
    root._focusView()
    const prefs = root._svc.prefs
    if (prefs.sortKey === key) root._svc.setPref("sortDescending", prefs.sortDescending !== true)
    else {
      root._svc.setPref("sortKey", key)
      root._svc.setPref("sortDescending", false)
    }
    // onPrefsChanged re-sorts the in-memory projection; no rescan.
  }

  function _openColumnsMenu(point) {
    const entries = []
    for (let i = 0; i < root._allColumns.length; i++) {
      const col = root._allColumns[i]
      entries.push({
        label: col.label,
        indicator: "check",
        checked: root._svc.prefs.columnVisible?.[col.key] === true,
        payload: "col:" + col.key
      })
    }
    root._menuTarget = { kind: "columns" }
    root._menuEntries = entries
    folderMenu.openAt(point.x, point.y)
  }

  function _toggleColumn(key) {
    const next = Object.assign({}, root._svc.prefs.columnVisible)
    next[key] = next[key] !== true
    root._svc.setPref("columnVisible", next)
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
    // The Modified column always names the day as well as the clock,
    // including for an entry changed today (the File Manager's rule):
    // `now` pinned to the epoch takes the formatter's other-day branch.
    return Number(ms) > 0 ? Clock.formatTime(Number(ms), 0, root.use12h) : ""
  }

  // -------------------------------------------------------------- scrolling

  function _seekHorizontal(x) {
    const view = horizontalBar.targetView
    const track = horizontalBar.width
    const maxX = Math.max(0, view.contentWidth - view.width)
    if (track <= 1 || maxX <= 0) return
    listScrollX.stop()
    listGridScrollX.stop()
    view.contentX = Math.max(0, Math.min(maxX, (x / track) * maxX))
  }

  function _wheelScroll(wheel) {
    const pixel = wheel.pixelDelta
    const angle = wheel.angleDelta
    const view = root.prefs.view === "icons" ? gridView
      : root.prefs.view === "list" ? listGrid : listView
    const step = root.prefs.view === "icons"
      ? Math.max(48, root.cellHeight * 0.6) : Math.max(48, root.rowHeight * 3)
    // The angle delta is authoritative whenever an axis carries one:
    // on Wayland pixelDelta is surface units, not screen pixels (a
    // touchpad stroke arrives in them, beside an angle delta Qt
    // synthesizes at 12 per unit), so taking it literally crawls. The
    // shared WheelBoost rule: normalize the angle by 120 against the
    // pane step, and use the pixel delta only where no angle arrived.
    const fullNotch = Math.abs(angle.y) >= 120 || Math.abs(angle.x) >= 120
    const angleDy = (angle.y / 120) * step
    const angleDx = (angle.x / 120) * step
    const dy = angle.y !== 0 ? angleDy : pixel.y
    const dx = angle.x !== 0 ? angleDx : pixel.x
    if (dy === 0 && dx === 0) return
    const maxY = Math.max(0, view.contentHeight - view.height)
    const maxX = Math.max(0, view.contentWidth - view.width)
    const direct = !fullNotch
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
    if (view === listGrid) return vertical ? listGridScrollY : listGridScrollX
    return vertical ? listScrollY : listScrollX
  }

  function _stopWheelScroll() {
    listScrollY.stop()
    listScrollX.stop()
    listGridScrollY.stop()
    listGridScrollX.stop()
    gridScrollY.stop()
    gridScrollX.stop()
  }

  // ------------------------------------------------------------- path popup

  // The dropdown owns the wheel while it is open. Without this the wheel
  // falls through to the file view behind, which then scrolls instead of
  // (or together with) the suggestion list.
  function _pathSuggestWheel(wheel) {
    const angle = wheel.angleDelta ?? ({ x: 0, y: 0 })
    const pixel = wheel.pixelDelta ?? ({ x: 0, y: 0 })
    const step = 90
    const dy = Number(angle.y) !== 0 ? (Number(angle.y) / 120) * step
      : Number(pixel.y)
    if (Number.isFinite(dy) && dy !== 0) {
      const maxY = Math.max(0, pathSuggestList.contentHeight - pathSuggestList.height)
      if (maxY > 0) {
        pathSuggestList.contentY = Math.max(0, Math.min(maxY,
          pathSuggestList.contentY - dy))
      }
    }
    wheel.accepted = true
  }

  function _pathScrimWheel(wheel) {
    wheel.accepted = true
  }

  function _openPathPopup() {
    root.pathDraft = root.dir.endsWith("/") ? root.dir : root.dir + "/"
    root.pathSuggestIndex = -1
    root.pathPopupOpen = true
    root.pathSuggestions = []
    root._loadCompletions()
    Qt.callLater(function() {
      if (pathSuggestField.visible) pathSuggestField.grabFocus()
    })
  }

  function _closePathPopup() {
    root.pathPopupOpen = false
    root.pathSuggestIndex = -1
    root.pathSuggestions = []
    root._focusView()
  }

  function _loadCompletions() {
    if (!root.pathPopupOpen) return
    const base = root.pathBase
    const prefix = root.pathPrefix.toLowerCase()
    const generation = root._loadGen
    root._completionLoading = true
    root._completionBase = base
    root._request("list", {
      replaceKey: "pickerCompletion",
      path: base,
      showHidden: true,
      stream: false,
      limit: 500
    }, result => {
      if (!root.pathPopupOpen || generation !== root._loadGen) return
      root._completionLoading = false
      if (root.pathBase !== base) {
        root._loadCompletions()
        return
      }
      const current = FilePickerModel.normalizePath(root.dir)
      const out = []
      const entries = result.entries ?? []
      for (let i = 0; i < entries.length && out.length < 12; i++) {
        const entry = entries[i]
        if (entry?.isDir !== true) continue
        const name = String(entry.name ?? "")
        if (!name.toLowerCase().startsWith(prefix)) continue
        const path = String(entry.path ?? "")
        if (FilePickerModel.normalizePath(path) === current) continue
        out.push({ name: name, path: path, icon: "file-folder" })
      }
      // Folders first, then name: the backend already emits that order.
      root.pathSuggestions = out
      root.pathSuggestIndex = root.pathSuggestIndex >= 0 && root.pathSuggestIndex < out.length
        ? root.pathSuggestIndex : -1
    }, () => {
      if (generation === root._loadGen) root._completionLoading = false
    })
  }

  function _pathPicked(path) {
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

  // -------------------------------------------------------------- new folder

  function _openNewFolder() {
    if (root.dir === "") return
    root.newFolderName = ""
    root.newFolderOpen = true
    Qt.callLater(function() { if (newFolderField.visible) newFolderField.grabFocus() })
  }

  function _createFolder() {
    const name = FilePickerModel.cleanName(root.newFolderName)
    if (name === "") {
      root._showNotice("Choose a folder name")
      return
    }
    const target = FilePickerModel.joinPath(root.dir, name)
    root._request("mkdir", { path: target }, result => {
      root.newFolderOpen = false
      const created = String(result.entry?.path ?? target)
      root._navigate(created, true)
    }, error => {
      root._showNotice(String(error.message ?? "Could not create the folder"))
    })
  }

  // ---------------------------------------------------------------- deleting

  property bool deleteOpen: false
  property var _deleteTargets: []
  property bool _deleting: false

  readonly property string _deleteMessage: {
    const rows = Array.isArray(root._deleteTargets) ? root._deleteTargets : []
    if (rows.length === 1) {
      return "Delete \"" + String(rows[0]?.name ?? "")
        + "\" permanently? This cannot be undone."
    }
    if (rows.length > 1)
      return "Delete " + rows.length + " selected items permanently? This cannot be undone."
    return ""
  }

  function _deleteTarget(row) {
    return {
      name: String(row?.name ?? ""),
      path: String(row?.path ?? ""),
      pathKey: String(row?.pathKey ?? ""),
      isDir: row?.isDir === true
    }
  }

  function _deleteArg(row) {
    const key = String(row?.pathKey ?? "")
    if (key !== "") {
      return { path: String(row?.path ?? ""), pathKey: key }
    }
    return String(row?.path ?? "")
  }

  function _selectedDeleteRows() {
    const out = []
    for (let i = 0; i < root.selectedPaths.length; i++) {
      const row = root._rowForPath(root.selectedPaths[i])
      if (row !== null) out.push(root._deleteTarget(row))
    }
    if (out.length === 0 && root.selectedRow !== null && root.selectedRow !== undefined)
      out.push(root._deleteTarget(root.selectedRow))
    return out
  }

  function _trashSelection(rows) {
    const targets = Array.isArray(rows) ? rows : root._selectedDeleteRows()
    root._removeRows(targets, "trash")
  }

  function _confirmDelete(rows) {
    const targets = Array.isArray(rows) ? rows : root._selectedDeleteRows()
    if (targets.length === 0) return
    root._deleteTargets = targets
    root.deleteOpen = true
  }

  function _cancelDelete() {
    root.deleteOpen = false
  }

  function _deleteConfirmed() {
    const targets = root._deleteTargets
    root.deleteOpen = false
    root._removeRows(targets, "delete")
  }

  function _forgetDeleted(rows) {
    if (!Array.isArray(rows) || rows.length === 0) return
    const gone = Object.create(null)
    for (let i = 0; i < rows.length; i++) {
      const path = String(rows[i]?.path ?? "")
      if (path !== "") gone[path] = true
    }
    const kept = root.selectedPaths.filter(function(p) { return gone[p] !== true })
    const wasSelected = root.selectedPath !== "" && gone[root.selectedPath] === true
    root.selectedPaths = kept
    if (wasSelected)
      root.selectedPath = kept.length > 0 ? kept[kept.length - 1] : ""
    if (root.anchorPath !== "" && gone[root.anchorPath] === true) {
      root.anchorIndex = -1
      root.anchorPath = ""
    }
    root._loadDir()
  }

  function _removeRows(rows, command) {
    if (root._deleting) return
    const targets = Array.isArray(rows)
      ? rows.filter(function(row) { return String(row?.path ?? "") !== "" }) : []
    if (targets.length === 0) return
    if (!root._canCreateHere) {
      root._showNotice(root.dir === "" ? "No folder is open" : "This folder is read-only")
      return
    }
    const trash = command === "trash"
    const visit = root._svc.current
    const paths = targets.map(function(row) { return root._deleteArg(row) })
    root._deleting = true
    root._request(command, { paths: paths }, function(result) {
      root._deleting = false
      if (visit === null || root._svc.current !== visit) return
      const failed = Array.isArray(result?.failed) ? result.failed : []
      const failedPaths = Object.create(null)
      const failedKeys = Object.create(null)
      for (let i = 0; i < failed.length; i++) {
        const path = String(failed[i]?.path ?? "")
        const key = String(failed[i]?.pathKey ?? "")
        if (path !== "") failedPaths[path] = true
        if (key !== "") failedKeys[key] = true
      }
      const gone = targets.filter(function(row) {
        return failedPaths[String(row.path ?? "")] !== true
          && (String(row.pathKey ?? "") === "" || failedKeys[String(row.pathKey)] !== true)
      })
      if (gone.length > 0) root._forgetDeleted(gone)
      if (failed.length > 0) {
        const message = String(failed[0]?.message ?? "")
        const prefix = failed.length === 1
          ? (trash ? "Could not move to the Trash" : "Could not delete")
          : failed.length + (trash ? " items could not be moved to the Trash"
            : " items could not be deleted")
        root._showNotice(message !== "" ? prefix + ": " + message : prefix)
      } else if (gone.length === 1) {
        root._showNotice(trash
          ? "Moved " + String(gone[0].name ?? "") + " to the Trash"
          : "Deleted " + String(gone[0].name ?? ""))
      } else if (gone.length > 1) {
        root._showNotice(trash
          ? "Moved " + gone.length + " items to the Trash"
          : "Deleted " + gone.length + " items")
      }
    }, function(error) {
      root._deleting = false
      if (visit === null || root._svc.current !== visit) return
      root._showNotice(String(error?.message
        ?? (trash ? "Could not move to the Trash" : "Could not delete")))
    })
  }

  // ----------------------------------------------------------------- menus

  property var _menuEntries: []
  readonly property bool menusOpen: folderMenu.open || filterMenu.open
    || sortMenu.open || choiceMenu.open
  property var _menuTarget: null

  property string _choiceMenuId: ""

  function _openChoiceMenu(choiceId, fieldItem) {
    const choice = root.choices.find(function(c) { return String(c?.id ?? "") === choiceId })
    if (choice === undefined) return
    root._choiceMenuId = choiceId
    const entries = []
    const options = Array.isArray(choice.options) ? choice.options : []
    for (let i = 0; i < options.length; i++) {
      entries.push({
        label: String(options[i].label ?? options[i].id ?? ""),
        indicator: "radio",
        checked: String(options[i].id ?? "") === String(root._choiceSelections[choiceId] ?? ""),
        payload: choiceId + "|" + String(options[i].id ?? "")
      })
    }
    choiceMenu.entries = entries
    choiceMenu.minWidth = fieldItem.width
    choiceMenu.openFor(fieldItem.mapToItem(content, 0, 0, fieldItem.width, fieldItem.height))
  }

  function _choiceMenuActivated(entry) {
    const payload = String(entry?.payload ?? "")
    const at = payload.indexOf("|")
    if (at < 0) return
    const next = Object.assign({}, root._choiceSelections)
    next[payload.substring(0, at)] = payload.substring(at + 1)
    root._choiceSelections = next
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

  function _openKeyboardMenu() {
    if (root.newFolderOpen || root.propsOpen || root.unlockOpen || root.authOpen
        || root.driveOpen || root.deleteOpen) return
    const row = root.selectedRow
    let point = null
    if (row !== null) {
      const index = root.rows.indexOf(row)
      const view = root.prefs.view === "icons" ? gridView
        : root.prefs.view === "list" ? listGrid : listView
      const item = view !== null && view !== undefined ? view.itemAtIndex(index) : null
      if (item)
        point = item.mapToItem(content, item.width / 2, item.height / 2)
    }
    if (point === null) {
      if (row !== null) {
        root._openFolderMenu(row, listingArea.mapToItem(content, listingArea.width / 2, listingArea.height / 2))
        return
      }
      point = listingArea.mapToItem(content, listingArea.width / 2, listingArea.height / 2)
    }
    if (row !== null) root._openFolderMenu(row, point)
    else root._openEmptyMenu(point)
  }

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
    const bookmarkPath = row.isDir === true ? row.path : FilePickerModel.parentPath(row.path)
    if (bookmarkPath === "") return
    const bookmarkLabel = row.isDir === true ? row.name : FilePickerModel.basename(bookmarkPath)
    const prefix = row.isDir === true ? "" : "parent folder "
    const multiple = root.selectedPaths.length > 1
    const items = []
    if (row.isDir === true) {
      items.push({ label: "Open in This Window", icon: "file-folder", payload: "open" })
    } else {
      items.push({ label: "Open", icon: "file", payload: "openFile" })
    }
    items.push({ label: multiple ? "Copy All Paths" : "Copy Path",
      icon: "text-input", payload: "copyPath" })
    items.push({ label: "Properties", icon: "info", payload: "properties" })
    items.push({ separator: true })
    if (root._svc.isBookmarked(bookmarkPath)) {
      items.push({ label: "Remove " + prefix + "bookmark", icon: "book", payload: "remove" })
    } else {
      items.push({ label: "Add " + prefix + "to bookmarks", icon: "book", payload: "add" })
    }
    const canDelete = root._canCreateHere && !root._deleting
    const deleteTip = root._canCreateHere ? "" : "This folder is read-only"
    items.push({ separator: true })
    items.push({ label: "Move to Trash", icon: "trash", payload: "trash",
      enabled: canDelete, disabledTip: deleteTip })
    items.push({ label: "Delete Permanently", icon: "trash", iconColor: "red",
      payload: "delete", enabled: canDelete, disabledTip: deleteTip })
    root._menuEntries = items
    root._menuTarget = { kind: "row", path: bookmarkPath, label: bookmarkLabel,
      row: row, rows: root.selectedPaths.slice() }
    folderMenu.openAt(point.x, point.y)
  }

  function _openBookmarkMenu(bookmark, point) {
    root._menuEntries = [
      { label: "Open", icon: "file-folder", payload: "open" },
      { label: "Copy Path", icon: "text-input", payload: "copyPath" },
      { separator: true },
      { label: "Remove Bookmark", icon: "book", payload: "remove" }
    ]
    root._menuTarget = { kind: "bookmark", path: bookmark.path, label: bookmark.label }
    folderMenu.openAt(point.x, point.y)
  }

  function _openPlaceMenu(place, point) {
    root._menuEntries = [
      { label: "Open", icon: "file-folder", payload: "open" },
      { label: "Copy Path", icon: "text-input", payload: "copyPath" }
    ]
    root._menuTarget = { kind: "place", path: place.path, label: place.label }
    folderMenu.openAt(point.x, point.y)
  }

  function _openNetworkAdd() {
    if (!root._networkAvailable) return
    root._openDriveDialog("add", null)
  }

  function _openNetworkHeaderMenu(point) {
    root._menuTarget = { kind: "networksHeader" }
    root._menuEntries = [
      { label: "Add Network Drive...", icon: "link", payload: "driveAdd" }
    ]
    folderMenu.openAt(point.x, point.y)
  }

  function _openDriveDialog(mode, row) {
    root._driveMode = mode === "edit" ? "edit" : "add"
    root._driveEditId = mode === "edit" ? String(row?.id ?? "") : ""
    root._driveLabel = mode === "edit" ? String(row?.label ?? "") : ""
    root._driveUri = String(row?.uri ?? "")
    root._driveUsername = mode === "edit" && String(row?.username ?? "") !== ""
      ? String(row.username) : root._networkUsername(row?.uri)
    root._driveSecret = ""
    root._driveError = ""
    root.driveOpen = true
    Qt.callLater(function() {
      if (driveUriField.visible) driveUriField.grabFocus()
    })
  }

  function _savedDrives() {
    return root._listOf(root._svc.savedNetworks)
  }

  function _submitDrive() {
    const uri = String(root._driveUri ?? "").trim()
    const username = String(root._driveUsername ?? "").trim()
    if (!NetworkDrives.isRemoteUri(uri)) {
      root._driveError = "Enter a network address such as smb://server/share"
      return
    }
    const scheme = NetworkDrives.schemeOf(uri)
    const rest = uri.substring(uri.indexOf("://") + 3)
    const authority = rest.split(/[/?#]/)[0]
    if (scheme === "" || authority === "") {
      root._driveError = "This address is incomplete"
      return
    }
    if (root._networkSchemes.length > 0 && !root._networkSchemes.includes(scheme)) {
      root._driveError = "This protocol is not available on this system"
      return
    }
    const entry = {
      id: root._driveEditId !== "" ? root._driveEditId : NetworkDrives.uriKey(uri),
      label: String(root._driveLabel ?? "").trim() !== ""
        ? String(root._driveLabel).trim() : root._locationName(uri),
      uri: uri,
      username: username
    }
    const wasAdd = root._driveMode === "add"
    const secret = String(root._driveSecret ?? "")
    // Saved drives are read-only in the picker (the File Manager owns
    // the list); connecting still works for a fresh entry.
    const saved = root._svc.saveNetworkDrive(entry)
    root.driveOpen = false
    root._loadNetworks()
    if (!saved)
      root._showNotice("Saved drives are managed in the File Manager")
    if (wasAdd)
      root._connectNetwork(entry, username, secret)
  }

  function _removeDrive(row) {
    const uri = String(row?.uri ?? "")
    if (uri === "") return
    // Read-only here: removal happens in the File Manager.
    if (!root._svc.removeNetworkDrive(uri)) {
      root._showNotice("Saved drives are managed in the File Manager")
      return
    }
    root._loadNetworks()
    root._showNotice("Removed " + String(row.label ?? root._locationName(uri)))
  }

  property bool driveOpen: false
  property string _driveMode: "add"
  property string _driveEditId: ""
  property string _driveLabel: ""
  property string _driveUri: ""
  property string _driveUsername: ""
  property string _driveSecret: ""
  property string _driveError: ""

  function _openNetworkMenu(row, point) {
    if (!row) return
    const connected = row.mounted === true
    root._menuTarget = { kind: "network", device: row }
    root._menuEntries = [
      { label: connected ? "Open" : "Connect", icon: connected ? "file-folder" : "link",
        payload: "deviceOpen" },
      { label: "Copy Path", icon: "text-input", payload: "copyUri" },
      ...(row.pinned === true ? [
        { separator: true },
        { label: "Edit Drive...", icon: "edit", payload: "driveEdit" },
        { label: "Remove Drive", icon: "xmark", payload: "driveRemove" }
      ] : []),
      { separator: true },
      { label: "Properties", icon: "info", payload: "deviceProperties" }
    ]
    folderMenu.openAt(point.x, point.y)
  }

  function _openDeviceMenu(device, point) {
    if (!device) return
    if (root._devicePortable(device)) {
      root._openNetworkMenu(device, point)
      return
    }
    const mounted = device.mounted !== false
    const hidden = root._deviceHidden(device)
    const entries = []
    if (mounted) {
      entries.push({ label: "Open", icon: "file-folder", payload: "deviceOpen" })
      if (device.system !== true) {
        entries.push({ separator: true })
        entries.push({ label: "Unmount", icon: "hard-drive", payload: "deviceUnmount" })
      }
    } else if (device.locked === true) {
      entries.push({ label: "Unlock", icon: "lock", payload: "deviceUnlock" })
    } else {
      entries.push({ label: "Mount", icon: "hard-drive", payload: "deviceMount" })
    }
    entries.push({ separator: true })
    entries.push({ label: "Properties", icon: "info", payload: "deviceProperties" })
    entries.push({ label: "Refresh Disks", icon: "rotate-cw", payload: "refreshDevices" })
    // Removable media is transient, so it has no permanent sidebar slot to
    // hide; only fixed disks and the system row offer the hide entry.
    if (device.removable !== true) {
      entries.push({ separator: true })
      entries.push(hidden
        ? { label: "Unhide", icon: "eye", payload: "deviceUnhide" }
        : { label: "Hide from sidebar", icon: "eye-closed", payload: "deviceHide" })
    }
    root._menuTarget = { kind: "device", device: device }
    root._menuEntries = entries
    folderMenu.openAt(point.x, point.y)
  }

  function _openDeviceHeaderMenu(point) {
    root._menuTarget = { kind: "devicesHeader" }
    root._menuEntries = [
      { label: root.showHiddenDevices ? "Hide hidden disks" : "Show hidden disks",
        icon: root.showHiddenDevices ? "eye-closed" : "eye",
        indicator: "check", checked: root.showHiddenDevices === true,
        payload: "showHiddenDevices", enabled: root.hiddenDeviceCount > 0 },
      { separator: true },
      { label: "Refresh Disks", icon: "rotate-cw", payload: "refreshDevices" }
    ]
    folderMenu.openAt(point.x, point.y)
  }

  function _openEmptyMenu(point) {
    root._menuTarget = { kind: "empty" }
    root._menuEntries = [
      { label: "Create New Folder", icon: "file-folder", payload: "mkdir",
        enabled: root._canCreateHere },
      { separator: true },
      { label: "Copy Path", icon: "text-input", payload: "copyCurrentPath" },
      { label: "Select All", icon: "selection", payload: "selectAll",
        enabled: root.multiple },
      { label: "Show Hidden Files", icon: root.prefs.showHidden ? "eye" : "eye-closed",
        indicator: "check", checked: root.prefs.showHidden === true,
        payload: "toggleHidden" },
      { separator: true },
      { label: "Properties", icon: "info", payload: "folderProperties" }
    ]
    folderMenu.openAt(point.x, point.y)
  }

  readonly property bool _canCreateHere: root.dir !== "" && root.dirWritable

  function _copyPaths(paths) {
    const clean = (paths ?? []).filter(function(p) { return String(p ?? "") !== "" })
    if (clean.length === 0) return
    root._svc.setClipboard(clean.join("\n"))
    root._showNotice(clean.length === 1 ? "Copied path" : "Copied " + clean.length + " paths")
  }

  function _menuActivated(entry) {
    const target = root._menuTarget
    if (!entry || target === null) return
    if (String(entry.payload ?? "").startsWith("col:")) {
      root._toggleColumn(String(entry.payload).substring(4))
      return
    }
    switch (String(entry.payload ?? "")) {
    case "open":
      if (target.path) root._navigate(target.path, true)
      break
    case "openFile":
      if (target.row) root._activateRow(target.row)
      break
    case "add":
      root._svc.addBookmark(target.path, target.label)
      break
    case "remove":
      root._svc.removeBookmark(target.path)
      break
    case "copyPath":
      if (target.kind === "row")
        root._copyPaths(target.rows && target.rows.length > 0 ? target.rows : [target.row?.path])
      else if (target.path)
        root._copyPaths([target.path])
      break
    case "copyCurrentPath":
      root._copyPaths([root.dir])
      break
    case "selectAll":
      root._selectAllRows()
      break
    case "toggleHidden":
      root._toggleHidden()
      break
    case "mkdir":
      root._openNewFolder()
      break
    case "trash":
      root._trashSelection()
      break
    case "delete":
      root._confirmDelete()
      break
    case "properties":
      if (target.row) root._showRowProperties(target.row)
      break
    case "folderProperties":
      root._showFolderProperties()
      break
    case "deviceOpen":
      if (target.device) root._activateDevice(target.device)
      break
    case "driveAdd":
      root._openNetworkAdd()
      break
    case "driveEdit":
      if (target.device) root._openDriveDialog("edit", target.device)
      break
    case "driveRemove":
      if (target.device) root._removeDrive(target.device)
      break
    case "copyUri":
      if (target.device?.uri) root._copyPaths([String(target.device.uri)])
      else if (target.device?.path) root._copyPaths([String(target.device.path)])
      break
    case "deviceMount":
      if (target.device) root._mountDevice(target.device)
      break
    case "deviceUnlock":
      if (target.device) root._promptUnlock(target.device)
      break
    case "deviceUnmount":
      if (target.device) root._unmountDevice(target.device)
      break
    case "deviceProperties":
      if (target.device) root._showDeviceProperties(target.device)
      break
    case "refreshDevices":
      root._loadPlaces()
      break
    case "showHiddenDevices":
      root._toggleHiddenDrives()
      break
    case "deviceHide":
      if (target.device?.removable !== true)
        root._setDeviceHidden(target.device, true)
      break
    case "deviceUnhide":
      root._setDeviceHidden(target.device, false)
      break
    }
  }

  function _showProperties(title, rows) {
    root._propsTitle = String(title ?? "")
    root._propsRows = rows ?? []
    root.propsOpen = true
  }

  function _showRowProperties(row) {
    const apply = facts => {
      const isDir = facts?.isDir === true || row.isDir === true
      root._showProperties(row.name, [
        { label: "Path", value: row.path },
        { label: "Type", value: String(facts?.typeLabel ?? row.typeLabel ?? "") },
        { label: "MIME Type", value: String(facts?.mime ?? row.mime ?? "") },
        ...(isDir ? [] : [{ label: "Size", value: FilePickerModel.formatSize(Number(facts?.size ?? row.size)) }]),
        { label: "Modified", value: facts?.modified ? root._modifiedLabel(Number(facts.modified)) : "" },
        { label: "Created", value: facts?.created ? root._modifiedLabel(Number(facts.created)) : "" },
        { label: "Permissions", value: String(facts?.permissions ?? row.permissions ?? "") },
        { label: "Owner", value: String(facts?.owner ?? row.owner ?? "") },
        { label: "Group", value: String(facts?.group ?? row.group ?? "") },
        ...(facts?.isSymlink === true || row.isSymlink === true
          ? [{ label: "Link Target", value: String(facts?.target ?? row.target ?? "") }] : [])
      ].filter(function(r) { return String(r.value ?? "") !== "" }))
    }
    if (String(row.pathKey ?? "") !== "" || String(row.path ?? "") !== "")
      root._statEntry(row, (facts, error) => apply(error === null ? facts : row))
    else
      apply(row)
  }

  function _showFolderProperties() {
    root._statEntry({ path: root.dir, pathKey: "" }, (facts, error) => {
      if (error !== null || facts === null) {
        root._showNotice(String(error?.message ?? "Could not read this folder"))
        return
      }
      root._showRowProperties(Object.assign({}, facts, { name: FilePickerModel.basename(root.dir) || root.dir }))
    })
  }

  function _showDeviceProperties(device) {
    const total = Number(device.totalBytes)
    const free = Number(device.freeBytes)
    root._showProperties(root._deviceLabel(device), [
      { label: "Device", value: String(device.device ?? "") },
      { label: "File System", value: String(device.fstype ?? "") },
      { label: "Mount Point", value: String(device.mountPath ?? device.path ?? "") },
      { label: "State", value: device.mounted === false ? "Not mounted" : "Mounted" },
      ...(total > 0 ? [{ label: "Capacity", value: FilePickerModel.formatSize(total) }] : []),
      ...(free >= 0 && total > 0 ? [{ label: "Free Space", value: FilePickerModel.formatSize(free) }] : [])
    ].filter(function(r) { return String(r.value ?? "") !== "" }))
  }

  property bool propsOpen: false
  property string _propsTitle: ""
  property var _propsRows: []

  function _closeMenus() {
    if (folderMenu.open) folderMenu.open = false
    if (filterMenu.open) filterMenu.open = false
    if (sortMenu.open) sortMenu.open = false
    if (choiceMenu.open) choiceMenu.open = false
  }

  function _escape() {
    if (root.deleteOpen) {
      root._cancelDelete()
      return
    }
    if (root.driveOpen) {
      root.driveOpen = false
      return
    }
    if (root.authOpen) {
      root.authOpen = false
      return
    }
    if (root.unlockOpen) {
      root.unlockOpen = false
      return
    }
    if (root.propsOpen) {
      root.propsOpen = false
      return
    }
    if (root.newFolderOpen) {
      root.newFolderOpen = false
      return
    }
    if (root.pathPopupOpen) {
      root._closePathPopup()
      return
    }
    if (folderMenu.open || filterMenu.open || sortMenu.open || choiceMenu.open) {
      root._closeMenus()
      return
    }
    root._svc.dismiss()
  }

  // ------------------------------------------------------------------ keys

  function _keyPressed(event) {
    if (event.key === Qt.Key_Escape) {
      event.accepted = true
      root._escape()
      return
    }
    if (root.deleteOpen) return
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
    if (ctrl && event.key === Qt.Key_1) {
      event.accepted = true
      root._setView("icons")
      return
    }
    if (ctrl && event.key === Qt.Key_2) {
      event.accepted = true
      root._setView("list")
      return
    }
    if (ctrl && event.key === Qt.Key_3) {
      event.accepted = true
      root._setView("details")
      return
    }
    if (event.key === Qt.Key_Menu
        || (event.key === Qt.Key_F10 && (event.modifiers & Qt.ShiftModifier) !== 0)) {
      event.accepted = true
      root._openKeyboardMenu()
      return
    }
    if (pathField.focused || pathSuggestField.focused || newFolderField.focused
        || (unlockBox.visible && unlockBox.input.activeFocus)
        || (authPasswordBox.visible && authPasswordBox.input.activeFocus)
        || (driveUriField.visible && driveUriField.focused)) return
    if (event.key === Qt.Key_Down) {
      event.accepted = true
      root._step(1)
    } else if (event.key === Qt.Key_Up) {
      event.accepted = true
      root._step(-1)
    } else if (event.key === Qt.Key_Right) {
      event.accepted = true
      root._horizontalStep(1)
    } else if (event.key === Qt.Key_Left) {
      event.accepted = true
      root._horizontalStep(-1)
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      event.accepted = true
      root._acceptSelection()
    } else if (event.key === Qt.Key_Backspace) {
      event.accepted = true
      root._goUp()
    } else if (event.key === Qt.Key_A && ctrl && root.multiple) {
      event.accepted = true
      root._selectAllRows()
    } else if (event.key === Qt.Key_Delete || (ctrl && event.key === Qt.Key_D)) {
      event.accepted = true
      const shift = (event.modifiers & Qt.ShiftModifier) !== 0
      if (shift) root._confirmDelete()
      else root._trashSelection()
    }
  }

  function _zoomBy(delta) {
    root._svc.setPref("zoom", root.zoom + delta)
  }

  function _resetZoom() {
    root._svc.setPref("zoom", 0)
  }

  // ------------------------------------------------------------- rubber band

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
      const columns = root._gridColumns()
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
    } else if (root.prefs.view === "list") {
      // Column flow: the band covers whole cells column by column, and
      // the index walks down a column before moving right.
      const a = listGrid.mapFromItem(rubberBand, root._rubberStartX, root._rubberStartY)
      const b = listGrid.mapFromItem(rubberBand, root._rubberX, root._rubberY)
      const left = Math.min(a.x, b.x)
      const right = Math.max(a.x, b.x)
      const top = Math.min(a.y, b.y) + listGrid.contentY - listGrid.originY
      const bottom = Math.max(a.y, b.y) + listGrid.contentY - listGrid.originY
      const rowsPerCol = root._listRowsPerColumn()
      const firstCol = Math.max(0, Math.floor((left + listGrid.contentX
        - listGrid.originX) / root.listColumnWidth))
      const lastCol = Math.max(0, Math.floor((right + listGrid.contentX
        - listGrid.originX) / root.listColumnWidth))
      const firstRow = Math.max(0, Math.floor(top / root.rowHeight))
      const lastRow = Math.min(rowsPerCol - 1, Math.floor(bottom / root.rowHeight))
      for (let c = firstCol; c <= lastCol; c++) {
        for (let r = firstRow; r <= lastRow; r++) {
          const index = FileListLayout.indexAt(c, r, rowsPerCol)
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
      const columns = root._gridColumns()
      const col = Math.floor((p.x + gridView.contentX) / root.cellWidth)
      const row = Math.floor((p.y + gridView.contentY) / root.cellHeight)
      const index = row * columns + col
      return index >= 0 && index < root.rows.length ? index : -1
    }
    if (root.prefs.view === "list") {
      const q = listGrid.mapFromItem(rubberBand, x, y)
      if (q.x < 0 || q.y < 0 || q.x >= listGrid.width || q.y >= listGrid.height) return -1
      const col = Math.floor((q.x + listGrid.contentX
        - listGrid.originX) / root.listColumnWidth)
      const row = Math.floor((q.y + listGrid.contentY
        - listGrid.originY) / root.rowHeight)
      const index = FileListLayout.indexAt(col, row, root._listRowsPerColumn())
      return index >= 0 && index < root.rows.length ? index : -1
    }
    const p = listView.mapFromItem(rubberBand, x, y)
    if (p.x < 0 || p.y < 0 || p.x >= listView.width || p.y >= listView.height) return -1
    const index = Math.floor((p.y + listView.contentY) / root.rowHeight)
    return index >= 0 && index < root.rows.length ? index : -1
  }

  function _reconcileOverlay() {
    if (root._overlayOpen && !root._edgeHovered && !root._panelHovered)
      root._overlayOpen = false
  }

  // The edge dwell is interaction scheduling, not an animation clock: the
  // reveal itself runs on the shared _overlayReveal progress above.
  property Timer _overlayDwell: Timer {
    interval: 300
    running: root.compactLayout && root._sidebarRequested && root._edgeHovered
      && !root._overlayOpen && !root._overlayBlocked && !root.menusOpen
    onTriggered: root._overlayOpen = true
  }

  function _resizeSidebar(x) {
    root.sidebarWidth = Math.max(140, Math.min(360, x))
  }

  function _commitSidebarWidth() {
    root._svc.setPref("sidebarWidth", Math.round(root.sidebarWidth))
  }

  function _beginColumnResize(key, sceneX, startWidth) {
    root._columnKey = String(key)
    root._columnStartX = sceneX
    root._columnStartWidth = startWidth
  }

  function _moveColumnResize(sceneX) {
    const delta = Math.round(sceneX - root._columnStartX)
    const next = Math.max(64, Math.min(320, root._columnStartWidth + delta))
    const widths = Object.assign({}, root._colWidths)
    widths[root._columnKey] = next
    root._colWidths = widths
  }

  function _endColumnResize() {
    if (root._columnKey === "") return
    root._svc.setPref("columns", Object.assign({}, root._colWidths))
    root._columnKey = ""
  }

  function _cellText(key, row) {
    if (row === null || row === undefined) return ""
    switch (key) {
    case "size": return row.isDir ? "" : FilePickerModel.formatSize(row.size)
    case "modified": return root._modifiedLabel(row.modified)
    case "created": return root._modifiedLabel(row.created)
    case "type": return String(row.typeLabel ?? "")
    case "path": return String(row.path ?? "")
    case "permissions": return String(row.permissions ?? "")
    case "octal": return String(row.octal ?? "")
    case "owner": return String(row.owner ?? "")
    case "group": return String(row.group ?? "")
    default: return ""
    }
  }

  property bool newFolderOpen: false
  property string newFolderName: ""

  property Timer _noticeTimer: Timer {
    id: noticeTimer
    interval: 4200
    onTriggered: root.notice = ""
  }

  property Timer _probeTimer: Timer {
    id: probeTimer
    interval: 180
    onTriggered: root._probeTarget()
  }

  property Timer _mediaTimer: Timer {
    id: mediaProbeTimer
    interval: 180
    onTriggered: root._loadMediaInfo()
  }

  property Timer _navFade: Timer {
    id: navFade
    interval: root.fadeMs
    onTriggered: {
      const pending = root._pendingNavPath
      const remember = root._pendingNavRemember
      root._pendingNavPath = ""
      if (pending !== "" && root._svc.current !== null)
        root._commitNavigate(pending, remember)
      else
        root.viewOpacity = 1
    }
  }

  property Timer _viewFade: Timer {
    id: viewFade
    interval: root.fadeMs
    onTriggered: {
      const pending = root._pendingView
      root._pendingView = ""
      if (pending !== "" && root._svc.current !== null)
        root._svc.setPref("view", pending)
      root.viewOpacity = 1
    }
  }

  property Timer _reloadTimer: Timer {
    id: reloadTimer
    property int generation: -1
    interval: 140
    onTriggered: {
      if (generation === root._loadGen && root._svc.current !== null)
        root._loadDir()
    }
  }

  property Timer _devicesTimer: Timer {
    id: devicesTimer
    interval: 200
    onTriggered: root._loadPlaces()
  }

  property Timer _placesPoll: Timer {
    interval: 5000
    repeat: true
    running: root._presented
    onTriggered: root._loadPlaces()
  }

  property Timer _deviceHideTimer: Timer {
    id: deviceHideTimer
    interval: Ui.normalMs
    onTriggered: {
      root._setShowHiddenDrives(false)
      root._deviceRemoveKeys = ({})
    }
  }

  property Timer _deviceRevealTimer: Timer {
    id: deviceRevealTimer
    interval: Ui.normalMs
    onTriggered: root._deviceRevealKeys = ({})
  }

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
  property NumberAnimation _listGridScrollY: NumberAnimation {
    id: listGridScrollY
    target: listGrid
    property: "contentY"
    duration: root.scrollMs
    easing.type: Easing.OutCubic
  }
  property NumberAnimation _listGridScrollX: NumberAnimation {
    id: listGridScrollX
    target: listGrid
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

  property VbFileView _previewFile: VbFileView {
    id: previewFile
    printErrors: false
    preload: false
    onLoaded: root._previewLanded()
  }

  // The host window owns the toplevel: its stable title is what the
  // Hyprland float rule matches. These edges keep the visit
  // state in step with the surface mapping; a missed first edge is
  // harmless because _begin runs the same places/focus work on attach.
  Connections {
    target: root.window

    function onVisibleChanged() {
      if (!root._presented) {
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
        mediaProbeTimer.stop()
      } else {
        root._loadPlaces()
        Qt.callLater(root._focusView)
      }
    }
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

      // One reorderable device section. Rows keep the File Manager's uniform
      // 36px height and 2px rhythm, follow the pointer while dragging, and
      // the other rows animate into the gap. Rows are declared through the
      // column's rowContent path, so the shared engine owns the slots, the
      // shift animation and the single accent insertion line.
      component DeviceColumn: FileSidebarReorderColumn {
        id: deviceList
        property var devices: []
        rows: devices
        rowHeight: 36
        rowGap: 2
        collapseCheck: row => root._deviceRemoveKeys[root._deviceKey(row)] === true

        rowContent: Component {
          Item {
            id: deviceRow

            property int rowIndex: -1
            property var rowData: ({})

            anchors.fill: parent

            FileSidebarRow {
              width: parent.width
              // The row owns its own animated height; overriding it here made
              // hiding a disk collapse instantly while bookmarks glided.
              rowHeight: deviceList.rowHeight
              hostItem: content
              suppressed: root.newFolderOpen || root.pathPopupOpen
              tallObjectName: "filePickerDeviceRow"
              deviceProgressObjectName: "filePickerDeviceProgress"
              deviceUsageObjectName: "filePickerDeviceUsageBar"
              iconName: String(deviceRow.rowData?.icon ?? "hard-drive")
              label: root._deviceLabel(deviceRow.rowData)
              path: String(deviceRow.rowData?.path ?? "")
              tipLines: root._deviceTipLines(deviceRow.rowData)
              tipSide: "top"
              usageRatio: root._deviceUsageRatio(deviceRow.rowData)
              tall: true
              reorderable: true
              reorderIndex: deviceRow.rowIndex
              busy: root._deviceBusyKey === root._deviceKey(deviceRow.rowData)
                || (root._networkBusyKey !== ""
                  && root._networkBusyKey
                    === root._networkUriKey(deviceRow.rowData?.uri))
              dimmed: root._deviceHidden(deviceRow.rowData)
              settleInsert: root._deviceRevealKeys[root._deviceKey(deviceRow.rowData)] === true
              settleRemove: root._deviceRemoveKeys[root._deviceKey(deviceRow.rowData)] === true
              recentMount: String(deviceRow.rowData?.device ?? "") === root._recentMountDevice
              active: deviceRow.rowData?.mounted !== false
                && root.dir === deviceRow.rowData?.path
              onActivated: root._activateDevice(deviceRow.rowData)
              onContextMenu: (point) => root._openDeviceMenu(deviceRow.rowData, point)
              onReorderBegin: (at, sceneY) => deviceList.beginDrag(at, sceneY)
              onReorderDrag: (at, sceneY) => deviceList.updateDrag(sceneY)
              onReorderDrop: (at, sceneY) => {
                deviceList.updateDrag(sceneY)
                deviceList.endDrag()
              }
              onReorderCancel: deviceList.cancelDrag()
            }
          }
        }
      }

      component ToolbarButton: Rectangle {
        id: tool
        property string iconName: ""
        property string tip: ""
        property bool active: false
        property bool usable: true
        // Suppress the hint while a popup this button opened is expanded.
        property bool suppressed: false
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
          cursorShape: Qt.ArrowCursor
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
          suppressed: tool.suppressed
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

        Text {
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          anchors.left: column.alignRight ? sortGlyphSlot.right : parent.left
          anchors.right: column.alignRight ? parent.right : sortGlyphSlot.left
          verticalAlignment: Text.AlignVCenter
          text: column.label
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: root.viewFont
          font.bold: column.sorted
          horizontalAlignment: column.alignRight ? Text.AlignRight : Text.AlignLeft
          rightPadding: column.alignRight ? 7 : 0
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.LeftButton | Qt.RightButton
          cursorShape: Qt.ArrowCursor
          onClicked: (mouse) => {
            if (mouse.button === Qt.RightButton)
              root._openColumnsMenu(mapToItem(content, mouse.x, mouse.y))
            else
              root._setSort(column.key)
          }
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
        readonly property bool hiddenName: modelData.hidden === true
          || String(modelData.name).startsWith(".")
        width: root.rowWidth
        height: root.rowHeight
        radius: RoundingPolicy.radius
        clip: true
        color: row.picked ? Ui.tint("accent", 0.16)
          : !root.menusOpen && rowHover.containsMouse
            ? Ui.tint("accent", 0.07)
            : row.modelData.stripe === 1 ? Ui.tint("foreground_1", 0.035) : "transparent"
        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: Ui.s
          // Dot entries stay reachable but read as secondary in every mode.
          opacity: row.hiddenName ? 0.7 : 1
          FileRowArtwork {
            anchors.verticalCenter: parent.verticalCenter
            entry: row.modelData
            iconSize: root.rowIconSize
            zoom: root.zoom
            thumbnailsActive: row.visible
            viewMode: root.prefs.view === "list" ? "list" : "details"
            engine: root._backend
            kindEnabled: row.modelData.kind === "image"
              || row.modelData.kind === "video" || row.modelData.kind === "audio"
            iconName: row.modelData.icon
            iconColorKey: row.modelData.isDir ? "accent" : "foreground_1"
          }
          Text {
            width: Math.max(60, root.nameColumnWidth)
            anchors.verticalCenter: parent.verticalCenter
            text: row.modelData.name
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: root.viewFont
            font.italic: row.modelData.isSymlink === true
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
          Repeater {
            model: root._visibleColumns
            delegate: Text {
              required property var modelData
              readonly property string colKey: String(modelData.key ?? "")
              width: root._colW(colKey)
              anchors.verticalCenter: parent.verticalCenter
              readonly property string cellText: root._cellText(colKey, row.modelData)
              text: cellText
              color: Ui.tint("foreground_1", 0.68)
              font.family: Ui.fontFamily
              font.pixelSize: root.viewFont
              horizontalAlignment: cellText === "" ? Text.AlignHCenter
                : colKey === "size" ? Text.AlignRight : Text.AlignLeft
              rightPadding: cellText !== "" && colKey === "size" ? 7 : 0
              elide: cellText === "" ? Text.ElideNone
                : colKey === "type" ? Text.ElideMiddle : Text.ElideRight
              clip: true
              wrapMode: Text.NoWrap
              textFormat: Text.PlainText
            }
          }
        }
        // One outline per contiguous run of selected rows (the shared
        // FileSelectionOutline owns the run edges and the isolated border).
        FileSelectionOutline {
          selected: row.picked
          joinAbove: row.abovePicked && row.picked
          joinBelow: row.belowPicked && row.picked
        }
        MouseArea {
          id: rowHover
          anchors.fill: parent
          hoverEnabled: true
          // Left clicks, double clicks and rubber-band drags belong to the
          // full-surface rubberBand overlay; each row only owns its context
          // menu. Keeping a second left-click path here made the two surfaces
          // disagree about double clicks.
          acceptedButtons: Qt.RightButton
          onClicked: (mouse) => {
            if (mouse.button === Qt.RightButton)
              root._openFolderMenu(row.modelData, mapToItem(content, mouse.x, mouse.y))
          }
        }
      }

      // The List view's cell: the shared FileListRow presentation with
      // the picker's selection lookup and context menu supplied here.
      // Left input stays with the rubberBand overlay, as in every mode.
      component CompactRow: FileListRow {
        id: compactRow
        required property int index
        required property var modelData
        readonly property bool hiddenName: modelData.hidden === true
          || String(modelData.name).startsWith(".")

        width: listGrid.cellWidth
        height: listGrid.cellHeight
        entry: compactRow.modelData
        engine: root._backend
        iconSize: root.rowIconSize
        fontSize: root.viewFont
        zoom: root.zoom
        picked: root._selectedLookup[modelData.path] === true
        dimmed: compactRow.hiddenName
        thumbnailsActive: listGrid.visible
        kindEnabled: modelData.kind === "image"
          || modelData.kind === "video" || modelData.kind === "audio"
        iconName: modelData.icon
        iconColorKey: modelData.isDir ? "accent" : "foreground_1"
        onContextMenuAt: (x, y) => {
          root._openFolderMenu(compactRow.modelData, compactRow.mapToItem(content, x, y))
        }
      }

      component GridCell: Item {
        id: cell
        required property int index
        required property var modelData
        readonly property bool picked: root._selectedLookup[modelData.path] === true
        readonly property bool hiddenName: modelData.hidden === true
          || String(modelData.name).startsWith(".")
        readonly property real artSize: FileListLayout.artSize(root.zoom)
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
              ? Ui.tint("accent", 0.07) : "transparent"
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
            FileArtTile {
              anchors.horizontalCenter: parent.horizontalCenter
              artObjectName: "filePickerGridArt"
              thumbnailObjectName: "filePickerGridThumbnail"
              iconObjectName: "filePickerGridIcon"
              entry: cell.modelData
              artSize: cell.artSize
              zoom: root.zoom
              engine: root._backend
              thumbnailActive: gridView.visible
              thumbnailPriority: 1
              kindEnabled: cell.modelData.kind === "image"
                || cell.modelData.kind === "video" || cell.modelData.kind === "audio"
              iconName: cell.modelData.icon
              iconColorKey: cell.modelData.isDir ? "accent" : "foreground_1"
            }
            // The label keeps its fixed three-line slot, so a long name
            // wraps then elides on the third line instead of growing the
            // cell or pushing the next grid row around.
            Item {
              width: gridView.cellWidth - 20
              height: FileListLayout.gridLabelLineHeight(Ui.fontS, root.zoom) * 3
              anchors.horizontalCenter: parent.horizontalCenter
              Text {
                anchors.fill: parent
                text: cell.modelData.name
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: FileListLayout.gridLabelFont(Ui.fontS, root.zoom)
                font.italic: cell.modelData.isSymlink === true
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignTop
                elide: Text.ElideRight
                maximumLineCount: 3
                wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                textFormat: Text.PlainText
              }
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
            usable: root.dir !== root._svc.home
            onClicked: root._navigate(root._svc.home, true)
          }
        }

        Rectangle {
          id: pathBar
          objectName: "filePickerPathBar"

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
            cursorShape: Qt.ArrowCursor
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
              cursorShape: Qt.ArrowCursor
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
            id: sortButton

            iconName: "sort"
            tip: "Sort: " + (root.prefs.sortKey === "name" ? "Name"
              : root.prefs.sortKey === "size" ? "Size"
              : root.prefs.sortKey === "modified" ? "Modified" : "Type")
            active: sortMenu.open
            suppressed: sortMenu.open
            onClicked: {
              root._focusView()
              if (sortMenu.open) {
                sortMenu.close()
                return
              }
              root._openSortMenu(sortButton.mapToItem(content, 0, 0, sortButton.width, sortButton.height))
            }
          }
          ToolbarButton {
            iconName: root._svc.prefs.showHidden ? "eye" : "eye-closed"
            tip: root._svc.prefs.showHidden ? "Hide hidden files" : "Show hidden files"
            active: root._svc.prefs.showHidden
            onClicked: root._toggleHidden()
          }
          ToolbarButton {
            iconName: "image"
            tip: root._svc.prefs.preview ? "Hide preview pane" : "Show preview pane"
            active: root._svc.prefs.preview
            onClicked: root._svc.setPref("preview", root._svc.prefs.preview !== true)
          }
          ToolbarButton {
            iconName: "book"
            tip: root._svc.prefs.bookmarksOpen ? "Hide bookmarks panel" : "Show bookmarks panel"
            active: root._svc.prefs.bookmarksOpen
            onClicked: root._svc.setPref("bookmarksOpen", root._svc.prefs.bookmarksOpen !== true)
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
          objectName: "filePickerSidebar"

          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: root._svc.prefs.bookmarksOpen ? root.sidebarWidth : 0
          visible: width > 0.5 && (!root.compactLayout || root._overlayReveal > 0.001)
          z: root.compactLayout ? 40 : 0
          clip: true
          color: Ui.solid("background_1")
          transform: Translate {
            x: root.compactLayout ? -root.sidebarWidth * (1 - root._overlayReveal) : 0
          }
          HoverHandler {
            onHoveredChanged: {
              root._panelHovered = hovered
              root._reconcileOverlay()
            }
          }
          // While the compact overlay is open the panel owns the wheel, even
          // when its column has nothing left to scroll: without this the
          // listing underneath jumped whenever the pointer happened to rest
          // on a non-scrolling part of the panel.
          WheelHandler {
            enabled: root.compactLayout && root._overlayOpen
            onWheel: (wheel) => wheel.accepted = true
          }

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
                id: placesSection
                objectName: "filePickerPlaces"
                width: parent.width
                height: placesColumn.implicitHeight

                Column {
                  id: placesColumn
                  width: parent.width
                  spacing: 1

                  FileSidebarHeader { text: "PLACES" }

                  Repeater {
                    model: root.places
                    delegate: FileSidebarRow {
                      required property var modelData
                      rowRole: "filePickerPlaceRow"
                      hostItem: content
                      suppressed: root.newFolderOpen || root.pathPopupOpen
                      iconName: modelData.icon
                      label: modelData.label
                      path: modelData.path
                      active: root.dir === modelData.path
                      usable: true
                      onActivated: {
                        root._focusView()
                        root._navigate(modelData.path, true)
                      }
                      onContextMenu: (point) => root._openPlaceMenu(modelData, point)
                    }
                  }
                  Item { width: parent.width; height: 4 }
                }
              }

              FileSidebarHeader {
                text: "BOOKMARKS"
                hostItem: content
              }

              FileBookmarkColumn {
                objectName: "filePickerBookmarkColumn"
                rows: root.bookmarkedRows
                currentPath: root.dir
                rowRole: "filePickerBookmarkRow"
                bookmarksReady: root._svc.bookmarksReady
                hostItem: content
                suppressed: root.newFolderOpen || root.pathPopupOpen
                onActivated: (path) => {
                  root._focusView()
                  root._navigate(path, true)
                }
                onStarClicked: (path) => root._svc.removeBookmark(path)
                onContextMenu: (row, point) => root._openBookmarkMenu(row, point)
                onMoved: (from, to) => root._moveVisibleBookmark(from, to)
              }

              Item {
                id: networksSection
                objectName: "filePickerNetworks"
                width: parent.width
                height: networksColumn.implicitHeight

                Column {
                  id: networksColumn
                  width: parent.width
                  spacing: 2

                  Item {
                    id: pickerNetworksHeader
                    objectName: "filePickerNetworksHeader"
                    width: parent.width
                    height: 36
                    Row {
                      anchors.left: parent.left
                      anchors.leftMargin: Ui.s
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: 7
                      Item {
                        id: pickerNetworksTitleSwap
                        anchors.verticalCenter: parent.verticalCenter
                        width: Math.max(pickerNetworksCapsTitle.implicitWidth,
                          pickerNetworksActionTitle.implicitWidth)
                        height: Math.max(pickerNetworksCapsTitle.implicitHeight,
                          pickerNetworksActionTitle.implicitHeight)
                        Behavior on width {
                          enabled: MotionPolicy.enabled
                          NumberAnimation { duration: Ui.fastMs }
                        }
                        Text {
                          id: pickerNetworksCapsTitle
                          objectName: "filePickerNetworksLabel"
                          anchors.verticalCenter: parent.verticalCenter
                          text: "NETWORKS"
                          color: Ui.solid("foreground_1")
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          font.bold: true
                          font.letterSpacing: 1.2
                          textFormat: Text.PlainText
                          opacity: (pickerNetworksHeaderHover.containsMouse
                            && root._networkAvailable ? 0 : 1)
                            * (root._networkLoaded && !root._networkAvailable ? 0.38 : 0.6)
                          Behavior on opacity {
                            enabled: MotionPolicy.enabled
                            NumberAnimation { duration: Ui.fastMs }
                          }
                        }
                        Text {
                          id: pickerNetworksActionTitle
                          objectName: "filePickerNetworksAction"
                          anchors.verticalCenter: parent.verticalCenter
                          text: "Add network drive"
                          color: Ui.solid("accent")
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          font.bold: false
                          font.letterSpacing: 0
                          textFormat: Text.PlainText
                          opacity: pickerNetworksHeaderHover.containsMouse
                            && root._networkAvailable ? 1 : 0
                          Behavior on opacity {
                            enabled: MotionPolicy.enabled
                            NumberAnimation { duration: Ui.fastMs }
                          }
                        }
                      }
                    }
                    MouseArea {
                      id: pickerNetworksHeaderHover
                      objectName: "filePickerNetworksAdd"
                      anchors.fill: parent
                      enabled: !(root.newFolderOpen || root.pathPopupOpen)
                      hoverEnabled: true
                      acceptedButtons: Qt.LeftButton | Qt.RightButton
                      cursorShape: root._networkAvailable
                        ? Qt.ArrowCursor : Qt.ForbiddenCursor
                      onWheel: (wheel) => wheel.accepted = false
                      onClicked: (mouse) => {
                        if (mouse.button === Qt.RightButton) {
                          root._openNetworkHeaderMenu(mapToItem(content, mouse.x, mouse.y))
                          return
                        }
                        root._openNetworkAdd()
                      }
                    }
                  }

                  Repeater {
                    model: root.networkRows
                    delegate: FileSidebarRow {
                      required property var modelData
                      rowRole: "filePickerNetworkRow"
                      hostItem: content
                      suppressed: root.newFolderOpen || root.pathPopupOpen
                      iconName: root._networkRowIcon(modelData)
                      label: String(modelData.label ?? "")
                      path: String(modelData.uri ?? "")
                      tipSide: "top"
                      italic: modelData.mounted === true
                      rowHeight: 36
                      usageRatio: root._networkUsageRatio(modelData)
                      usable: root._networkAvailable
                      busy: root._networkBusyKey !== ""
                        && root._networkBusyKey === root._networkUriKey(modelData.uri)
                      active: modelData.mounted === true
                        && String(modelData.fusePath ?? "") !== ""
                        && (root.dir === String(modelData.fusePath)
                          || root.dir.startsWith(String(modelData.fusePath) + "/"))
                      tip: String(modelData.uri ?? "")
                      tipLines: [{
                        icon: "link",
                        text: modelData.mounted === true ? "Connected" : "Click to connect"
                      }, {
                        icon: "file-network",
                        text: root._networkScheme(modelData.uri).toUpperCase()
                      }]
                      onActivated: root._activateNetwork(modelData)
                      onContextMenu: (point) => root._openNetworkMenu(modelData, point)
                    }
                  }

                  Item {
                    id: pickerNetworksPlaceholderSlot
                    visible: root.networkRows.length === 0
                    width: parent.width
                    height: pickerNetworksPlaceholder.height

                    FileSidebarRow {
                      id: pickerNetworksPlaceholder
                      objectName: "filePickerNetworkEmpty"
                      width: parent.width
                      height: 30
                      rowRole: "filePickerNetworkEmpty"
                      iconName: "ghost"
                      label: root._networkLoaded ? "No known networks" : "Reading networks..."
                      usable: false
                      muted: true
                    }
                  }
                }
              }

              Item {
                id: disksSection
                objectName: "filePickerDisks"
                width: parent.width
                height: disksColumn.implicitHeight

                Column {
                  id: disksColumn
                  width: parent.width
                  spacing: 1

                  FileSidebarHeader {
                    objectName: "filePickerDevicesHeader"
                    text: "DISKS"
                    hostItem: content
                    suppressed: root.newFolderOpen || root.pathPopupOpen
                    onContextMenu: (point) => root._openDeviceHeaderMenu(point)
                  }

                  DeviceColumn {
                    id: fixedDeviceColumn
                    objectName: "filePickerFixedDeviceColumn"
                    devices: root.fixedDevices
                    onMoved: (from, to) => root._moveDevice(root.fixedDevices, from, to)
                  }

                  Item {
                    id: removableSection
                    objectName: "filePickerRemovableDisks"
                    width: parent.width
                    readonly property bool populated: root.removableDevices.length > 0
                    property real presence: populated ? 1 : 0
                    property bool _settled: root._devicesLoaded
                    height: removableColumnBox.implicitHeight * presence
                    opacity: presence
                    clip: true
                    visible: presence > 0.001
                    Behavior on presence {
                      enabled: MotionPolicy.enabled && removableSection._settled
                      NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
                    }

                    Column {
                      id: removableColumnBox
                      width: parent.width
                      spacing: 1

                      FileSidebarHeader {
                        text: "REMOVABLE DISKS"
                        headerHeight: 40
                        hostItem: content
                      }

                      DeviceColumn {
                        id: removableColumn
                        objectName: "filePickerRemovableDeviceColumn"
                        devices: root.removableDevices
                        onMoved: (from, to) => root._moveDevice(root.removableDevices, from, to)
                      }
                    }
                  }
                }
              }
            }
          }

        }

        Divider {
          id: sidebarBorder
          objectName: "filePickerSidebarBorder"
          x: sidebar.width
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 1
          z: 2
          color: resizerHover.containsMouse || resizerHover.pressed
            ? Ui.tint("accent", 0.45) : Ui.tint("foreground_1", 0.13)
          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
          visible: sidebar.width > 0.5 && !root.compactLayout
        }

        Item {
          objectName: "filePickerLeftOverlayTrigger"
          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 24
          z: 39
          visible: root.compactLayout && root._sidebarRequested && !root._overlayOpen

          HoverHandler {
            id: leftEdgeHover
            onHoveredChanged: {
              root._edgeHovered = hovered
              if (!hovered) root._overlayBlocked = false
              root._reconcileOverlay()
            }
          }
        }

        Rectangle {
          id: sidebarResizer
          objectName: "filePickerSidebarResizer"

          x: sidebar.width - width / 2
          width: 10
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: sidebar.z + 20
          visible: sidebar.width > 0.5 && !root.compactLayout
          color: "transparent"

          MouseArea {
            id: resizerHover
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.LeftButton
            preventStealing: true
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
            onCanceled: root._commitSidebarWidth()
          }
        }

        // The scrollbar is a sibling of the resizer, not a child of the
        // sidebar: z only orders siblings, so inside the clipped panel the
        // resizer still won the last three pixels and a scrollbar drag
        // started a resize. Sitting here puts the thumb above the handle,
        // exactly like the File Manager's sidebar.
        Item {
          objectName: "filePickerSidebarScrollArea"
          x: sidebar.width - 4
          anchors.top: parent.top
          anchors.topMargin: Ui.s
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Ui.s
          width: 3
          z: sidebar.z + 21
          visible: sidebar.visible
            && sideFlick.contentHeight > sideFlick.height
          ScrollBar {
            objectName: "filePickerSidebarScroll"
            anchors.fill: parent
            flickable: sideFlick
            thickness: 3
            restingOpacity: 0.35
          }
        }

        Rectangle {
          id: listingArea

          anchors.left: root.compactLayout ? parent.left : sidebar.right
          anchors.right: previewPane.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          color: Ui.solid("background_0")
          clip: true

          MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            onClicked: (mouse) => {
              if (mouse.button === Qt.RightButton)
                root._openEmptyMenu(mapToItem(content, mouse.x, mouse.y))
              else
                root._focusView()
            }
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

            Item { width: Ui.s; height: 1 }
            Item { width: root.rowIconSize; height: 1 }
            ColumnHeader {
              label: "Name"
              key: "name"
              colWidth: root.nameColumnWidth
              height: detailsHeader.height
            }
            Repeater {
              model: root._visibleColumns
              delegate: ColumnHeader {
                required property var modelData
                label: String(modelData.label ?? "")
                key: String(modelData.key ?? "")
                colWidth: root._colW(key)
                height: detailsHeader.height
                alignRight: key === "size"
                resizable: true
              }
            }
          }

          MouseArea {
            id: rubberBand

            objectName: "filePickerRubberBand"
            anchors.fill: parent
            z: 2
            acceptedButtons: Qt.LeftButton
            preventStealing: true
            onPressed: (mouse) => {
              const index = root._rowIndexAt(mouse.x, mouse.y)
              if (index >= 0) {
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

            visible: root.prefs.view === "details"
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: detailsHeader.bottom
            anchors.bottom: parent.bottom
            anchors.leftMargin: root.leftViewMargin
            anchors.rightMargin: root.rightViewMargin
            anchors.topMargin: 0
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
            onContentYChanged: {
              if (root._page.hasMore && !root._page.loading
                  && contentY > contentHeight - height * 2)
                root._loadMore()
            }
          }

          // Conventional list: each row is a small icon and its name,
          // filled down the current column and then into the next one.
          // No header and no per-item column strip; the only overflow
          // is horizontal.
          GridView {
            id: listGrid

            objectName: "filePickerListGrid"
            visible: root.prefs.view === "list"
            anchors.fill: parent
            anchors.leftMargin: root.leftViewMargin
            anchors.rightMargin: root.rightViewMargin
            anchors.topMargin: root.viewInset
            anchors.bottomMargin: root.viewInset
            clip: true
            model: viewModel
            flow: GridView.FlowTopToBottom
            cellWidth: root.listColumnWidth
            cellHeight: root.rowHeight
            reuseItems: false
            boundsBehavior: Flickable.StopAtBounds
            interactive: false
            opacity: root.viewOpacity
            delegate: CompactRow {}
            onContentYChanged: {
              if (root._page.hasMore && !root._page.loading
                  && contentY > contentHeight - height * 2)
                root._loadMore()
            }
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
            onContentYChanged: {
              if (root._page.hasMore && !root._page.loading
                  && contentY > contentHeight - height * 2)
                root._loadMore()
            }
          }

          Item {
            anchors.right: parent.right
            anchors.rightMargin: 1
            anchors.top: root.prefs.view === "list" ? listGrid.top : listView.top
            anchors.topMargin: 4
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 4
            width: 3
            z: 4
            opacity: root.viewOpacity
            visible: listView.visible || listGrid.visible
            ScrollBar {
              anchors.fill: parent
              flickable: root.prefs.view === "list" ? listGrid : listView
              thickness: 3
              restingOpacity: 0.38
            }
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
            ScrollBar { anchors.fill: parent; flickable: gridView; thickness: 3; restingOpacity: 0.38 }
          }

          Item {
            id: horizontalBar

            // Details rows and conventional-list columns both overflow
            // horizontally, so one hairline bar serves whichever is
            // visible, exactly as the File Manager's does.
            readonly property var targetView: root.prefs.view === "list" ? listGrid : listView

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 4
            height: 4
            z: 5
            opacity: root.viewOpacity * (horizontalHover.containsMouse
              || horizontalHover.pressed || horizontalBar.targetView.moving ? 1 : 0)
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.InOutQuad }
            }
            visible: root.prefs.view !== "icons"
              && horizontalBar.targetView.contentWidth > horizontalBar.targetView.width + 0.5

            Rectangle {
              anchors.fill: parent
              radius: RoundingPolicy.radius
              color: Ui.tint("foreground_1", 0.08)
            }
            Rectangle {
              id: horizontalThumb
              height: parent.height
              width: Math.max(24, horizontalBar.width * horizontalBar.targetView.width
                / Math.max(1, horizontalBar.targetView.contentWidth))
              x: Math.max(0, Math.min(horizontalBar.width - width,
                (horizontalBar.width - width) * horizontalBar.targetView.contentX
                / Math.max(1, horizontalBar.targetView.contentWidth
                  - horizontalBar.targetView.width)))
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
            visible: root.rows.length === 0 && root._streamRows === null
            iconName: root.loadError !== "" ? "circle-alert" : "file-folder"
            text: root.loading ? "Loading" : root.loadError !== ""
              ? root.loadError : "This folder is empty"
            textSize: Ui.fontS
            iconSize: 42
          }

          Text {
            anchors.left: parent.left
            anchors.leftMargin: Ui.m
            anchors.bottom: parent.bottom
            anchors.bottomMargin: Ui.s
            visible: root.truncated || root._page.hasMore
            opacity: root.viewOpacity
            text: root.truncated ? "Showing the first 250,000 entries"
              : "Showing the first 5,000 entries — scroll for more"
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
          width: root._previewRequested && !root.compactLayout ? 256 : 0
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
              height: previewThumb.hasThumbnail && previewThumb.implicitWidth > 0
                ? Math.max(90, Math.min(260, width * previewThumb.implicitHeight
                  / previewThumb.implicitWidth))
                : 138
              radius: RoundingPolicy.radius
              color: Ui.solid("background_2")
              clip: true

              FileThumbnail {
                id: previewThumb
                anchors.fill: parent
                entry: root.selectedRow
                active: previewPane.visible
                priority: 2
                zoom: root.zoom
                edge: 512
                engine: root._backend
                remoteMaxBytes: 0
                localMaxBytes: -1
                kindEnabled: root.selectedRow !== null
                  && (root.selectedRow.kind === "image" || root.selectedRow.kind === "video"
                    || root.selectedRow.kind === "audio")
                fillMode: Image.PreserveAspectFit
              }
              Loader {
                id: previewVideoLoader
                anchors.fill: parent
                // The multimedia backend is created only for a local video
                // row in a visible preview pane (the File Manager's rule).
                active: previewPane.visible && root.selectedRow !== null
                  && String(root.selectedRow.kind ?? "") === "video"
                  && String(root.selectedRow.path ?? "").startsWith("/")
                sourceComponent: FilePreviewVideo {
                  entry: root.selectedRow
                  surfaceObjectName: "filePickerPreviewVideoSurface"
                  transportObjectName: "filePickerPreviewTransport"
                  seekObjectName: "filePickerPreviewSeek"
                  durationObjectName: "filePickerPreviewDuration"
                }
              }
              Icon {
                anchors.centerIn: parent
                visible: !previewThumb.hasThumbnail
                  && !(previewVideoLoader.item?.hasVideo ?? false)
                size: 48
                name: root.selectedRow !== null ? root.selectedRow.icon : "file"
                colorKey: "foreground_1"
              }
            }

            ScrollLabel {
              visible: root.selectedRow !== null
              width: parent.width
              height: implicitHeight
              text: root.selectedRow !== null ? root.selectedRow.name : ""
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
                const size = row.isDir ? "Folder" : FilePickerModel.formatSize(row.size)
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

            Text {
              width: parent.width
              visible: root.selectedRow !== null && root.selectedRow.isSymlink === true
              text: "-> " + (root.selectedRow !== null ? root.selectedRow.target : "")
              color: Ui.tint("accent", 0.9)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideMiddle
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

                  Icon {
                    width: 12
                    height: 12
                    anchors.left: parent.left
                    anchors.verticalCenter: parent.verticalCenter
                    size: 12
                    name: mediaRow.modelData.icon
                    colorKey: "foreground_1"
                  }
                  Text {
                    anchors.left: parent.left
                    anchors.leftMargin: 20
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    text: mediaRow.modelData.label + ": " + mediaRow.modelData.value
                    color: Ui.tint("foreground_1", 0.68)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    elide: Text.ElideRight
                    textFormat: Text.PlainText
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
              text: "Select a file or a folder to see its detailed information."
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              wrapMode: Text.WordWrap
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
              + (root.stats.files > 0 ? ": " + FilePickerModel.formatSize(root.stats.bytes) : "")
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
            text: "Free space: " + FilePickerModel.formatSize(root.freeBytes)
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
          objectName: "filePickerPathScrim"
          anchors.fill: parent
          onClicked: root._closePathPopup()
          onWheel: (wheel) => root._pathScrimWheel(wheel)
        }
      }

      Rectangle {
        id: pathPopup
        objectName: "filePickerPathPopup"

        visible: root.pathPopupOpen
        x: pathBar.x
        width: pathBar.width
        anchors.top: parent.top
        anchors.topMargin: pathBar.y + pathBar.height
        height: Math.min(300, Math.max(38, root.pathSuggestions.length * 30 + Ui.m * 2))
        z: 31
        color: Ui.solid("background_0")
        topLeftRadius: 0
        topRightRadius: 0

        MouseArea {
          objectName: "filePickerPathPopupSurface"
          anchors.fill: parent
          onWheel: (wheel) => root._pathSuggestWheel(wheel)
        }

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
          objectName: "filePickerPathSuggestList"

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
          // Wheel scrolling is handled by the popup's own handlers so the
          // list cannot hand the event to the view behind it.
          interactive: false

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
              objectName: "filePickerPathSuggestion"
              anchors.fill: parent
              hoverEnabled: true
              onClicked: root._pathPicked(suggestionRow.modelData.path)
              onWheel: (wheel) => root._pathSuggestWheel(wheel)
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
        height: 54 + (root.choicesVisible ? root.choices.length * 32 + 10 : 0)
        color: Ui.solid("background_1")

        Divider {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
        }

        Column {
          anchors.fill: parent
          spacing: 0

          Item {
            width: parent.width
            height: root.choicesVisible ? root.choices.length * 32 + 10 : 0
            visible: root.choicesVisible

            Column {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.top: parent.top
              anchors.topMargin: 5
              spacing: 2

              Repeater {
                model: root.choices

                delegate: Item {
                  id: choiceRow
                  required property var modelData
                  width: parent.width
                  height: 30
                  readonly property string choiceId: String(modelData.id ?? "")
                  readonly property var options: Array.isArray(modelData.options)
                    ? modelData.options : []
                  readonly property string selectedId: String(
                    root._choiceSelections[choiceId] ?? "")
                  readonly property string selectedLabel: {
                    for (let i = 0; i < choiceRow.options.length; i++) {
                      if (String(choiceRow.options[i].id ?? "") === choiceRow.selectedId)
                        return String(choiceRow.options[i].label ?? choiceRow.options[i].id ?? "")
                    }
                    return choiceRow.selectedId
                  }

                  Row {
                    anchors.left: parent.left
                    anchors.leftMargin: Ui.m
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Ui.s

                    Text {
                      width: 150
                      anchors.verticalCenter: parent.verticalCenter
                      text: String(choiceRow.modelData.label ?? "")
                      color: Ui.solid("foreground_0")
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontS
                      elide: Text.ElideRight
                      textFormat: Text.PlainText
                    }

                    Rectangle {
                      id: choiceField
                      visible: choiceRow.options.length > 0
                      width: 210
                      height: 26
                      anchors.verticalCenter: parent.verticalCenter
                      radius: RoundingPolicy.radius
                      color: choiceHover.containsMouse || choiceMenu.open
                        ? Ui.tint("foreground_1", 0.1) : Ui.solid("background_0")
                      border.width: 1
                      border.color: choiceHover.containsMouse || choiceMenu.open
                        ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)

                      Text {
                        anchors.left: parent.left
                        anchors.leftMargin: Ui.s
                        anchors.right: parent.right
                        anchors.rightMargin: 28
                        anchors.verticalCenter: parent.verticalCenter
                        text: choiceRow.selectedLabel
                        color: Ui.solid("foreground_0")
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontS
                        elide: Text.ElideRight
                        textFormat: Text.PlainText
                      }
                      Icon {
                        anchors.right: parent.right
                        anchors.rightMargin: Ui.s
                        anchors.verticalCenter: parent.verticalCenter
                        size: 12
                        name: "chevron-right"
                        colorKey: "foreground_1"
                        rotation: choiceMenu.open && root._choiceMenuId === choiceRow.choiceId ? -90 : 90
                      }
                      MouseArea {
                        id: choiceHover
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.ArrowCursor
                        onClicked: root._openChoiceMenu(choiceRow.choiceId, choiceField)
                      }
                    }

                    Row {
                      visible: choiceRow.options.length === 0
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: Ui.s

                      CheckBox {
                        anchors.verticalCenter: parent.verticalCenter
                        checked: choiceRow.selectedId === "true"
                      }
                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: choiceRow.selectedId === "true" ? "Yes" : "No"
                        color: Ui.solid("foreground_0")
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontS
                        textFormat: Text.PlainText
                      }
                      MouseArea {
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.ArrowCursor
                        onClicked: {
                          const next = Object.assign({}, root._choiceSelections)
                          next[choiceRow.choiceId] = choiceRow.selectedId === "true"
                            ? "false" : "true"
                          root._choiceSelections = next
                        }
                      }
                    }
                  }
                }
              }
            }
          }

          Item {
            id: footerMain

            width: parent.width
            height: 54

            MouseArea {
              anchors.fill: parent
              onClicked: root._focusView()
            }

            InputField {
              id: pathField

              objectName: "filePickerPathField"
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
                cursorShape: Qt.ArrowCursor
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

              objectName: "filePickerFilterField"
              visible: root.filters.length > 1
              anchors.right: cancelButton.left
              // Hidden (single-filter request), the button collapses to
              // zero width and margin: the path field anchors to its
              // left edge, so it must sit flush at the Cancel button
              // instead of reserving space for an invisible control.
              anchors.rightMargin: visible ? Ui.s : 0
              anchors.verticalCenter: parent.verticalCenter
              // The button carries the full filter name; it yields only
              // when the footer geometry (path field floor plus the
              // action buttons) truly leaves no room for the whole name.
              width: visible ? Math.min(Math.max(190, filterFooterLabel.implicitWidth + 72),
                Math.max(190, footerMain.width - cancelButton.width
                  - actionButton.width - 4 * Ui.s - 160)) : 0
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
                  objectName: "filePickerFilterLabel"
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
                cursorShape: Qt.ArrowCursor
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
                  filterMenu.openFor(filterField.mapToItem(content, 0, 0, filterField.width, filterField.height))
                }
              }
              ToolTip {
                objectName: "filePickerFilterTip"
                anchorItem: filterFooterHover
                text: "File type filter"
                open: filterFooterHover.containsMouse
                suppressed: filterMenu.open
                side: "top"
                maxWidth: 180
              }
            }

            Button {
              id: cancelButton

              objectName: "filePickerCancelButton"
              anchors.right: actionButton.left
              anchors.rightMargin: 6
              anchors.verticalCenter: parent.verticalCenter
              height: 28
              variant: "outline"
              label: "Cancel"
              onClicked: root._svc.dismiss()
            }

            Button {
              id: actionButton

              anchors.right: parent.right
              anchors.rightMargin: Ui.s
              anchors.verticalCenter: parent.verticalCenter
              height: 28
              variant: "primary"
              enabled: !root._validating && (root.folderMode ? root.dir !== ""
                : root.saveMode ? root.pathText.trim() !== ""
                  && root._kindProbed && root._targetProbed
                : root._selectedFiles().length > 0)
              label: {
                if (root.saveMode)
                  return root.targetExists && !root.replaceConfirmed ? "Replace"
                    : (FilePickerModel.stripMnemonic(root.request?.acceptLabel ?? "") || "Save")
                if (root.folderMode)
                  return FilePickerModel.stripMnemonic(root.request?.acceptLabel ?? "") || "Select Folder"
                if (root.multiple && root.selectedPaths.length > 1)
                  return FilePickerModel.stripMnemonic(root.request?.acceptLabel ?? "")
                    || ("Open " + root.selectedPaths.length)
                return FilePickerModel.stripMnemonic(root.request?.acceptLabel ?? "") || "Open"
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
        }
      }

      // ------------------------------------------------------------ popups
      Rectangle {
        objectName: "filePickerPopupScrim"
        visible: root._dialogKind !== "" && root._dialogReveal > 0.001
        opacity: root._dialogReveal
        anchors.fill: parent
        z: 44
        color: "#66000000"

        MouseArea {
          anchors.fill: parent
          enabled: root._dialogOpen
          onClicked: {
            root.propsOpen = false
            root.unlockOpen = false
            root.authOpen = false
            root.driveOpen = false
            root.newFolderOpen = false
            root._cancelDelete()
          }
        }
      }

      Rectangle {
        objectName: "filePickerPropsCard"
        visible: root._dialogKind === "props" && root._dialogReveal > 0.001
        opacity: root._dialogReveal
        scale: 0.97 + 0.03 * root._dialogReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root._dialogReveal) }
        anchors.centerIn: parent
        width: 440
        height: propsColumn.implicitHeight + Ui.m * 2
        z: 45
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)

        MouseArea { anchors.fill: parent; enabled: root.propsOpen }

        Column {
          id: propsColumn
          anchors.fill: parent
          anchors.margins: Ui.m
          spacing: Ui.s

          Text {
            width: parent.width
            text: root._propsTitle
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: true
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }

          Repeater {
            model: root._propsRows
            delegate: Row {
              required property var modelData
              width: parent.width
              spacing: Ui.s
              Text {
                width: 110
                text: modelData.label + ":"
                color: Ui.tint("foreground_1", 0.6)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                textFormat: Text.PlainText
              }
              Text {
                width: parent.width - 110 - Ui.s
                text: modelData.value
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                elide: Text.ElideMiddle
                textFormat: Text.PlainText
              }
            }
          }

          Row {
            anchors.right: parent.right
            spacing: Ui.s
            Button {
              height: 28
              variant: "primary"
              label: "Close"
              onClicked: root.propsOpen = false
            }
          }
        }
      }

      Rectangle {
        objectName: "filePickerDeleteCard"
        visible: root._dialogKind === "delete" && root._dialogReveal > 0.001
        opacity: root._dialogReveal
        scale: 0.97 + 0.03 * root._dialogReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root._dialogReveal) }
        anchors.centerIn: parent
        width: 400
        height: deleteColumn.implicitHeight + Ui.m * 2
        z: 45
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)

        MouseArea { anchors.fill: parent; enabled: root.deleteOpen }

        Column {
          id: deleteColumn
          anchors.fill: parent
          anchors.margins: Ui.m
          spacing: Ui.s

          Text {
            objectName: "filePickerDeleteTitle"
            width: parent.width
            text: "Delete permanently"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: true
            textFormat: Text.PlainText
          }
          Text {
            objectName: "filePickerDeleteMessage"
            width: parent.width
            text: root._deleteMessage
            color: Ui.tint("foreground_1", 0.72)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            wrapMode: Text.Wrap
            textFormat: Text.PlainText
          }
          Row {
            anchors.right: parent.right
            spacing: Ui.s
            Button {
              objectName: "filePickerDeleteCancel"
              height: 28
              variant: "outline"
              label: "Cancel"
              onClicked: root._cancelDelete()
            }
            Button {
              objectName: "filePickerDeleteConfirm"
              height: 28
              variant: "primary"
              danger: true
              label: "Delete"
              onClicked: root._deleteConfirmed()
            }
          }
        }
      }

      Rectangle {
        objectName: "filePickerUnlockCard"
        visible: root._dialogKind === "unlock" && root._dialogReveal > 0.001
        opacity: root._dialogReveal
        scale: 0.97 + 0.03 * root._dialogReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root._dialogReveal) }
        anchors.centerIn: parent
        width: 372
        height: unlockColumn.implicitHeight + Ui.m * 2
        z: 45
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)

        MouseArea { anchors.fill: parent; enabled: root.unlockOpen }

        Column {
          id: unlockColumn
          anchors.fill: parent
          anchors.margins: Ui.m
          spacing: Ui.s

          Text {
            text: "Unlock volume"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: true
            textFormat: Text.PlainText
          }
          Text {
            width: parent.width
            text: root._unlockTarget !== null
              ? "Enter the passphrase for " + root._deviceLabel(root._unlockTarget) + "."
              : ""
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
          PasswordBox {
            id: unlockBox
            width: parent.width
            height: 44
            text: root._unlockSecret
            onEdited: (text) => { root._unlockSecret = text }
            onSubmitted: (text) => root._submitUnlock(text)
          }
          Row {
            anchors.right: parent.right
            spacing: Ui.s
            Button {
              height: 28
              variant: "outline"
              label: "Cancel"
              onClicked: root.unlockOpen = false
            }
            Button {
              height: 28
              variant: "primary"
              label: "Unlock"
              enabled: root._unlockSecret !== ""
              onClicked: root._submitUnlock(root._unlockSecret)
            }
          }
        }
      }

      Rectangle {
        objectName: "filePickerAuthCard"
        visible: root._dialogKind === "auth" && root._dialogReveal > 0.001
        opacity: root._dialogReveal
        scale: 0.97 + 0.03 * root._dialogReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root._dialogReveal) }
        anchors.centerIn: parent
        width: 372
        height: authColumn.implicitHeight + Ui.m * 2
        z: 45
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)

        MouseArea { anchors.fill: parent; enabled: root.authOpen }

        Column {
          id: authColumn
          anchors.fill: parent
          anchors.margins: Ui.m
          spacing: Ui.s

          Text {
            text: "Connect to network location"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: true
            textFormat: Text.PlainText
          }
          Text {
            width: parent.width
            text: root._authRow !== null ? String(root._authRow.uri ?? "") : ""
            color: Ui.tint("foreground_1", 0.6)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
          InputField {
            width: parent.width
            height: 30
            placeholder: "Username"
            fieldColor: Ui.solid("background_0")
            clearable: false
            fontSize: Ui.fontS
            value: root._authUsername
            onEdited: (text) => { root._authUsername = text }
          }
          PasswordBox {
            id: authPasswordBox
            width: parent.width
            height: 44
            text: root._authSecret
            onEdited: (text) => { root._authSecret = text }
            onSubmitted: (text) => root._connectNetwork(root._authRow, root._authUsername, text)
          }
          Row {
            anchors.right: parent.right
            spacing: Ui.s
            Button {
              height: 28
              variant: "outline"
              label: "Cancel"
              onClicked: root.authOpen = false
            }
            Button {
              height: 28
              variant: "primary"
              label: "Connect"
              onClicked: root._connectNetwork(root._authRow, root._authUsername, root._authSecret)
            }
          }
        }
      }

      Rectangle {
        objectName: "filePickerDriveCard"
        visible: root._dialogKind === "drive" && root._dialogReveal > 0.001
        opacity: root._dialogReveal
        scale: 0.97 + 0.03 * root._dialogReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root._dialogReveal) }
        anchors.centerIn: parent
        width: 400
        height: driveColumn.implicitHeight + Ui.m * 2
        z: 45
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)

        MouseArea { anchors.fill: parent; enabled: root.driveOpen }

        Column {
          id: driveColumn
          anchors.fill: parent
          anchors.margins: Ui.m
          spacing: Ui.s

          Text {
            text: root._driveMode === "edit" ? "Edit Network Drive" : "Add Network Drive"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: true
            textFormat: Text.PlainText
          }
          InputField {
            width: parent.width
            height: 30
            placeholder: "Label (optional)"
            fieldColor: Ui.solid("background_0")
            clearable: false
            fontSize: Ui.fontS
            value: root._driveLabel
            onEdited: (text) => { root._driveLabel = text }
          }
          InputField {
            id: driveUriField
            width: parent.width
            height: 30
            placeholder: "Address, e.g. smb://server/share"
            leadingIcon: "link"
            fieldColor: Ui.solid("background_0")
            clearable: false
            fontSize: Ui.fontS
            value: root._driveUri
            onEdited: (text) => { root._driveUri = text; root._driveError = "" }
            onAccepted: root._submitDrive()
            onEscaped: root.driveOpen = false
          }
          InputField {
            width: parent.width
            height: 30
            placeholder: "Username (optional)"
            fieldColor: Ui.solid("background_0")
            clearable: false
            fontSize: Ui.fontS
            value: root._driveUsername
            onEdited: (text) => { root._driveUsername = text }
          }
          PasswordBox {
            width: parent.width
            height: 44
            text: root._driveSecret
            onEdited: (text) => { root._driveSecret = text }
            onSubmitted: (text) => root._submitDrive()
          }
          Text {
            visible: root._driveError !== ""
            width: parent.width
            text: root._driveError
            color: Ui.solid("red")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            wrapMode: Text.Wrap
            textFormat: Text.PlainText
          }
          Row {
            anchors.right: parent.right
            spacing: Ui.s
            Button {
              height: 28
              variant: "outline"
              label: "Cancel"
              onClicked: root.driveOpen = false
            }
            Button {
              height: 28
              variant: "primary"
              label: root._driveMode === "edit" ? "Save" : "Add and Connect"
              onClicked: root._submitDrive()
            }
          }
        }
      }

      // ---------------------------------------------------------- new folder
      Rectangle {
        objectName: "filePickerNewFolderCard"
        visible: root._dialogKind === "newFolder" && root._dialogReveal > 0.001
        opacity: root._dialogReveal
        scale: 0.97 + 0.03 * root._dialogReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root._dialogReveal) }
        anchors.centerIn: parent
        width: 360
        height: 158
        z: 45
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)

        MouseArea { anchors.fill: parent; enabled: root.newFolderOpen }

        Column {
          anchors.fill: parent
          anchors.margins: Ui.m
          spacing: Ui.s

          Text {
            text: "New folder in " + root.dir
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: true
            elide: Text.ElideMiddle
            width: parent.width
            textFormat: Text.PlainText
          }

          InputField {
            id: newFolderField
            width: parent.width
            height: 30
            placeholder: "Folder name"
            leadingIcon: "file-folder"
            fieldColor: Ui.solid("background_0")
            clearable: false
            fontSize: Ui.fontS
            value: root.newFolderName
            onEdited: (text) => { root.newFolderName = text }
            onAccepted: root._createFolder()
            onEscaped: root.newFolderOpen = false
          }

          Row {
            anchors.right: parent.right
            spacing: Ui.s

            Button {
              height: 28
              variant: "outline"
              label: "Cancel"
              onClicked: root.newFolderOpen = false
            }
            Button {
              height: 28
              variant: "primary"
              label: "Create"
              enabled: FilePickerModel.cleanName(root.newFolderName) !== ""
              onClicked: root._createFolder()
            }
          }
        }
      }

      MouseArea {
        visible: folderMenu.open || filterMenu.open || sortMenu.open || choiceMenu.open
        anchors.fill: parent
        z: 40
        onClicked: root._closeMenus()
        onWheel: (wheel) => wheel.accepted = true
      }

      ContextMenu {
        id: folderMenu
        objectName: "filePickerFolderMenu"
        entries: root._menuEntries
        boundWidth: content.width
        boundHeight: content.height
        z: 41
        onActivated: (entry) => root._menuActivated(entry)
      }

      ContextMenu {
        id: filterMenu
        objectName: "filePickerFilterMenu"
        entries: []
        minWidth: filterField.width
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
        objectName: "filePickerSortMenu"
        entries: []
        boundWidth: content.width
        boundHeight: content.height
        z: 41
        onActivated: (entry) => {
          if (entry.payload === "direction") {
            root._svc.setPref("sortDescending", root._svc.prefs.sortDescending !== true)
          } else if (entry.payload === "hiddenLast") {
            root._svc.setPref("hiddenLast", root._svc.prefs.hiddenLast !== true)
          } else if (entry.payload === "foldersFirst") {
            root._svc.setPref("foldersFirst", root._svc.prefs.foldersFirst === false)
          } else {
            root._setSort(String(entry.payload))
          }
        }
      }

      ContextMenu {
        id: choiceMenu
        objectName: "filePickerChoiceMenu"
        entries: []
        boundWidth: content.width
        boundHeight: content.height
        preferred: "top"
        gap: 4
        z: 41
        onActivated: (entry) => root._choiceMenuActivated(entry)
      }
    }
}
