pragma ComponentBehavior: Bound

// The controller can show its native window while this content compiles.
// The window owns presentation only. Every directory read, stat, copy, move,
// rename, trash, search and open request goes through FileManagerBackend; the
// C++ process is the single filesystem authority. The visual vocabulary is
// deliberately the file picker's: the same 48px toolbar, sunken path field,
// zebra rows, accent selection outline, preview pane and footer strip.
import QtQuick
import QtQml.Models
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0
import "../Vibranium/Common/Core/theme/FileIcons.js" as FileIcons
import "../Vibranium/Common/Core/text/Clock.js" as ClockFmt
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri
import "../Vibranium/Common/Core/text/ImageExts.js" as ImageExts
import Vibranium.Common.Io 1.0
import "FileManagerGit.js" as GitSigns
import "FileManagerGrouping.js" as Grouping
import "FileManagerLayout.js" as Layout
import "FileManagerListing.js" as Listing
import "FileManagerNetworkProtocols.js" as NetworkProtocols
import "NotificationTimeout.js" as NotificationTimeout
import "../Vibranium/Common/Ui/NetworkDrives.js" as NetworkDrives
import "../Vibranium/Common/Ui/FileListLayout.js" as FileListLayout

QtObject {
  id: root

  readonly property Window window: root.controller?.surface ?? root._standaloneWindow
  property Window _standaloneWindow: null
  property bool _shownBefore: false
  readonly property string windowTitle: root.trashOpen ? "Trash - File Manager"
    : root.dir === "" ? "File Manager" : root._locationName(root.dir) + " - File Manager"
  property var controller: null
  property GtkBookmarkStore bookmarksStore: GtkBookmarkStore {}
  // This window's facade identity, supplied at construction. It namespaces
  // every backend replaceKey and watch slot this window owns and tags its
  // operations, so two windows sharing the one backend process can never
  // supersede, unwatch or cancel each other's work. Standalone probes
  // that construct the window directly get a private key instead.
  property string windowId: ""
  readonly property string _standaloneKey: "standalone-"
    + Math.random().toString(36).slice(2, 10)
  readonly property string _windowKey: root.windowId !== ""
    ? root.windowId : root._standaloneKey
  property bool capsOn: false
  signal capsToggleRequested()
  property string currentPath: root.trashOpen ? "trash:" : root.dir
  property int selectedCount: Math.max(root.selectedPaths.length, root.selectedKeys.length)

  // ------------------------------------------------------------- navigation
  property string dir: ""
  // Raw identity of the displayed folder, published by every listing reply.
  // Bulk rename uses it so a folder whose name is not valid UTF-8 is still an
  // exact target; the display path is never decoded back into a directory.
  property string dirKey: ""
  property var _back: []
  property var _forward: []
  property bool trashOpen: false
  property var tabs: []
  // Warm listings are optional projections. Tab identity, navigation and
  // selection state survive cache eviction.
  readonly property int _tabListingBudget: 4096
  property double _tabListingUse: 0
  property string activeTabId: ""
  property int _tabSeq: 0
  property bool tabsShown: false
  property string activePane: "main"
  property string renamingPath: ""
  property string renamingKey: ""
  property string renameDraft: ""
  property bool renameBusy: false
  readonly property bool renameIllegal: root._renameIllegal(root.renameDraft)

  // Split view owns a second directory tree, including its own tabs and
  // history. The view mode, sort and hidden-file settings mirror the main
  // listing live.
  property string splitDir: ""
  property string splitDirKey: ""
  property var splitTabs: []
  property string activeSplitTabId: ""
  property int _splitTabSeq: 0
  property var _splitBack: []
  property var _splitForward: []
  readonly property bool splitFocused: root.splitOpen && root.activePane === "split"
  property var splitBaseEntries: []
  property var splitRows: []
  property bool splitLoading: false
  property string splitError: ""
  property string splitSelectedPath: ""
  property string splitSelectedKey: ""
  property var splitSelectedPaths: []
  property var splitSelectedKeys: []
  property bool _writingSplitSelection: false
  onSplitSelectedPathsChanged: {
    if (root._writingSplitSelection) return
    // Internal selection writers assign the keys as well. Only fill keys for
    // an external path-only assignment, and never guess when the display text
    // is shared by more than one current row.
    const current = root.splitSelectedKeys
    let consistent = current.length === root.splitSelectedPaths.length
    for (let i = 0; consistent && i < current.length; i++) {
      if (String(current[i]) !== String(root.splitSelectedPaths[i])
          && root._knownPaths[String(current[i])] !== root.splitSelectedPaths[i])
        consistent = false
    }
    if (consistent && current.length > 0) return
    const keys = root._keysForPaths(root.splitSelectedPaths,
      root.splitTreeActive && root._splitDisplayIndex !== null
        ? root._splitViewModelRows : root.splitRows)
    root.splitSelectedKeys = keys
    if (root.splitSelectedKey === "" && keys.length > 0)
      root.splitSelectedKey = keys[keys.length - 1]
  }
  property int splitAnchorIndex: -1
  property string splitAnchorPath: ""
  property string splitDirOwner: ""
  property bool splitDirInGitRepo: false
  property bool splitDirWritable: false
  property string splitDirWritableReason: ""
  property real splitFreeBytes: -1
  property int _splitGen: 0
  property int _parkedSplitGen: -1
  property real _splitDragWidth: 0
  property real _splitResizeStartX: 0
  property real _splitResizeStartWidth: 0
  // Split visibility is this window's own state: seeded from the shared
  // preference (the template a fresh window opens with, and the value the
  // last closed window left behind) and then written only here and in
  // this window's session snapshot. Toggling split in one window never
  // opens it in another.
  property bool splitOpen: root.controller.app.prefs.splitOpen === true
  // Responsive layout keeps the three facts separate:
  // * requested visibility (prefs.sidebarOpen / prefs.preview) is user
  // intent and is never rewritten by a resize;
  // * available space is the live geometry constraint;
  // * effective visibility is requested && available, and it is the only
  // source for docked layout, panel painting and the toggle's feedback.
  // The transient compact hover reveal is a separate affordance, not another
  // effective state. The panel items themselves are reused in every state, so
  // switching modes never rebuilds a model or asks the backend for a listing.
  readonly property bool sidebarRequested: root.prefs.sidebarOpen === true
  readonly property bool previewRequested: root.prefs.preview === true
  // Seeded from the persisted prefs at construction, before the first compact
  // calculation. Assigning them later would replay the stored layout as a
  // transition from the defaults.
  property real sidebarWidth: root.controller.app.prefs.sidebarWidth
  property real previewWidth: root.controller.app.prefs.previewWidth
  // The window width is known before the content item has laid out, so boot
  // resolves compactness on that live value rather than on a transient zero.
  readonly property real layoutWidth: content.width > 0
    ? content.width : (root.window ? root.window.width : 0)
  readonly property real dockedSidebarWidth:
    root.sidebarRequested ? root.sidebarWidth : 0
  readonly property real dockedPreviewWidth:
    root.previewRequested ? root.previewWidth : 0
  // Five reference icon columns plus the grid's side insets: the amount of
  // file view that still reads as a file view beside two fixed panels.
  readonly property real comfortableViewportWidth:
    5 * Layout.cellWidth(0) + 2 * root.leftMargin
  readonly property bool compactLayout: root.layoutWidth > 0
    && root.layoutWidth - root.dockedSidebarWidth - root.dockedPreviewWidth
      < root.comfortableViewportWidth
  readonly property bool sidebarAvailable: !root.compactLayout
  readonly property bool sidebarEffective: root.sidebarRequested
    && root.sidebarAvailable
  // The preview and the body's clip share the compact transition.
  property real compactReveal: root.compactLayout ? 1 : 0
  Behavior on compactReveal {
    enabled: MotionPolicy.enabled && root._paneMotionReady
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  property real dockedPreviewProgress: root.previewRequested
    ? root.previewWidth : 0
  property bool _sidebarResizePressed: false
  property bool _previewResizePressed: false
  // The panel keeps its configured width. Its slide and the listing's
  // reserved space follow this same value until they reach the destination.
  property real sidebarLayoutWidth: root.sidebarEffective ? root.sidebarWidth : 0
  Behavior on sidebarLayoutWidth {
    enabled: MotionPolicy.enabled && root._paneMotionReady
      && !root._sidebarResizePressed
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  Behavior on dockedPreviewProgress {
    enabled: MotionPolicy.enabled && root._paneMotionReady
      && !root._previewResizePressed
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  readonly property real previewLayoutWidth:
    root.dockedPreviewProgress * (1 - root.compactReveal)
  readonly property bool sidebarDocked: root.sidebarEffective
  readonly property bool previewDocked: root.previewRequested
    && !root.compactLayout
  readonly property bool _overlayInputBlocked: root.modalActive
    || root.settingsOpen || root.diagnosticsOpen || root.networkDialogOpen
    || root.menuOpen || root._dragActive || root._rubberActive
    || root._splitRubberActive || root.renamingPath !== ""
  // In the docked layout the panel ends where the listing begins. Hover
  // extends that edge over the listing without changing the reserved width.
  readonly property real sidebarRightEdge: sidebarPanelReveal.visibleWidth

  // Split view divides the whole file view into two real panes. The default
  // width is exactly half of the available file-view area; a width saved by
  // dragging the divider takes over until the user resets it. The left pane
  // shrinks by the same animated width, so neither pane is an overlay.
  readonly property real fileViewWidth: Math.max(1,
    content.width - root.sidebarLayoutWidth - root.previewLayoutWidth)
  readonly property real splitAutoWidth: Math.max(200, Math.floor(root.fileViewWidth / 2))
  readonly property real splitPaneWidth: {
    const saved = Number(root.prefs.splitWidth)
    const maximum = Math.max(200, root.fileViewWidth - 200)
    const requested = Number.isFinite(saved) && saved > 0 ? saved : root.splitAutoWidth
    // A width that no longer fits the window falls back to the 50/50 default
    // instead of leaving the other pane unusably narrow.
    return requested >= 200 && requested <= maximum ? requested : root.splitAutoWidth
  }
  readonly property real splitActiveWidth: root._splitDragWidth > 0
    ? root._splitDragWidth : root.splitPaneWidth
  readonly property real splitVisibleWidth: root.splitReveal * root.splitActiveWidth
  readonly property real mainPaneWidth: Math.max(1, root.fileViewWidth - root.splitVisibleWidth)
  property real splitReveal: root.splitOpen ? 1 : 0
  Behavior on splitReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  onSplitRevealChanged: {
    if (!root.splitOpen && root.splitReveal <= 0.001)
      Qt.callLater(root._evictParkedSplitListing)
    else if (root.splitOpen && root.splitReveal >= 0.999)
      Qt.callLater(root._restoreParkedSplitScroll)
  }
  // A view-mode switch takes one frame: the incoming listing, its column
  // headers and the dependent geometry all land in their final state together,
  // on the first switch and every later one.
  // Search is a details result set regardless of the pane's chosen view. The
  // effective mode switches for as long as search is open, and the configured
  // view returns when it closes, so invoking search from Icons or List never
  // hides the parent-path column its results depend on.
  // Search is a details result set. Filter is a query over the folder's own
  // entries, so it keeps whichever view the user chose.
  // Per-folder view memory mirrors KDE Dolphin's local `.directory` metadata.
  // The backend owns the file I/O; these maps only cache values read from or
  // written to this window's folders, and never enter application state.
  property var _folderViews: ({})
  property var _folderViewKnown: ({})
  property var _folderViewLocal: ({})
  property var _folderViewPending: ({})
  property int _folderViewReadGen: 0
  readonly property bool folderViewMemoryActive: root.prefs.rememberIconViewPerFolder === true
  onFolderViewMemoryActiveChanged: {
    if (!root.folderViewMemoryActive) {
      root._folderViews = ({})
      root._folderViewKnown = ({})
      root._folderViewLocal = ({})
      root._folderViewPending = ({})
      return
    }
    root._loadFolderView(false)
    if (root.splitOpen) root._loadFolderView(true)
  }

  // `.directory` applies only to ordinary local folders. Trash, remote URIs
  // and elevated root browsing have no folder metadata to read or write.
  function _viewLocation(split) {
    if (split === true) {
      if (root.splitRootBrowseActive) return ""
      const splitPath = String(root.splitDir ?? "")
      return splitPath.startsWith("/") && !root._isRemoteUri(splitPath) ? splitPath : ""
    }
    if (root.trashOpen || root.rootBrowseActive) return ""
    const where = String(root.dir ?? "")
    return where.startsWith("/") && !root._isRemoteUri(where) ? where : ""
  }

  function _loadFolderView(split, force) {
    if (!root.folderViewMemoryActive) return
    const where = root._viewLocation(split)
    if (where === "") return
    if (root._folderViewLocal[where] === true) return
    if (root._folderViewPending[where] !== undefined) return
    if (force !== true && root._folderViewKnown[where] === true) return
    const token = ++root._folderViewReadGen
    const pending = Object.assign({}, root._folderViewPending)
    pending[where] = token
    root._folderViewPending = pending
    root._request("readFolderView", { path: where }, result => {
      if (root._folderViewPending[where] !== token) return
      const nextPending = Object.assign({}, root._folderViewPending)
      delete nextPending[where]
      root._folderViewPending = nextPending
      if (!root.folderViewMemoryActive) return
      if (root._folderViewLocal[where] === true) return
      const mode = String(result?.mode ?? "")
      const views = Object.assign({}, root._folderViews)
      if (["icons", "list", "details"].includes(mode)) views[where] = mode
      else delete views[where]
      root._folderViews = views
      const known = Object.assign({}, root._folderViewKnown)
      known[where] = true
      root._folderViewKnown = known
    }, () => {
      if (root._folderViewPending[where] !== token) return
      const nextPending = Object.assign({}, root._folderViewPending)
      delete nextPending[where]
      root._folderViewPending = nextPending
      if (!root.folderViewMemoryActive) return
      const known = Object.assign({}, root._folderViewKnown)
      known[where] = true
      root._folderViewKnown = known
    })
  }

  // When the option is on, a folder uses the ViewMode in its `.directory`
  // file and falls back to the shared default until that file has an entry.
  function _effectiveView(split, fallback) {
    const base = ["icons", "list", "details"].includes(String(fallback))
      ? String(fallback) : "details"
    if (!root.folderViewMemoryActive) return base
    const where = root._viewLocation(split)
    if (where === "") return base
    const stored = String(root._folderViews[where] ?? "")
    return ["icons", "list", "details"].includes(stored) ? stored : base
  }

  function _chooseView(view, split) {
    const clean = String(view ?? "")
    if (!["icons", "list", "details"].includes(clean)) return false
    const where = root._viewLocation(split)
    if (root.folderViewMemoryActive && where !== "") {
      // Keep the choice for this session even if the folder is read-only.
      const local = Object.assign({}, root._folderViewLocal)
      local[where] = true
      root._folderViewLocal = local
      const views = Object.assign({}, root._folderViews)
      views[where] = clean
      root._folderViews = views
      const known = Object.assign({}, root._folderViewKnown)
      known[where] = true
      root._folderViewKnown = known
      const pending = Object.assign({}, root._folderViewPending)
      delete pending[where]
      root._folderViewPending = pending
      root._request("writeFolderView", { path: where, mode: clean })
      return true
    }
    return root.controller.app.setPref(split === true ? "splitView" : "view", clean)
  }

  readonly property string mainViewMode: root.searchOpen
    && root.queryMode === "search" ? "details"
    : root._effectiveView(false, root.prefs.view)
  property real mainTabsReveal: root.tabsShown && root.tabs.length > 1 ? 1 : 0
  Behavior on mainTabsReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  readonly property string splitBaseViewMode: root._effectiveView(true,
    ["icons", "list", "details"].includes(String(root.prefs.splitView))
      ? String(root.prefs.splitView) : root.prefs.view)
  readonly property string splitViewMode: root.splitSearchOpen
    && root.splitQueryMode === "search" ? "details" : root.splitBaseViewMode
  readonly property string splitSortKey: ["name", "size", "modified", "type", "created", "git"]
    .includes(String(root.prefs.splitSortKey)) ? String(root.prefs.splitSortKey) : root.prefs.sortKey
  readonly property bool splitSortDescending: root.prefs.splitSortKey === undefined
    ? root.prefs.sortDescending === true : root.prefs.splitSortDescending === true
  readonly property string mainGroupKey: Grouping.normalizeGroupKey(root.prefs.groupKey)
  readonly property string splitGroupKey: {
    if (root.prefs.splitGroupKey === undefined) return root.mainGroupKey
    const raw = String(root.prefs.splitGroupKey)
    return Grouping.KEYS.includes(raw) ? raw : root.mainGroupKey
  }
  readonly property int groupHeaderFont:
    FileListLayout.groupHeaderFont(Ui.fontS, root.zoom)
  readonly property int groupHeaderHeight:
    FileListLayout.groupHeaderHeight(Ui.fontS, root.zoom)
  readonly property int splitGroupHeaderFont:
    FileListLayout.groupHeaderFont(Ui.fontS, root.splitZoom)
  readonly property int splitGroupHeaderHeight:
    FileListLayout.groupHeaderHeight(Ui.fontS, root.splitZoom)
  property var _mainTreeEnds: []
  property var _splitTreeEnds: []
  property var _mainGroups: []
  property var _splitGroups: []
  property var _mainChunks: []
  property var _splitChunks: []
  property int _mainGroupsRevision: 0
  property int _splitGroupsRevision: 0
  property var _mainCollapsedGroups: ({})
  property var _splitCollapsedGroups: ({})
  property var _groupHeaderBands: []
  property bool _groupAnimating: false
  property Timer _groupAnimTimer: Timer {
    interval: Math.max(Ui.fastMs, Ui.normalMs) + 80
    repeat: false
    onTriggered: {
      root._groupAnimating = false
      root._scheduleGroupedRelayout(false)
      root._scheduleGroupedRelayout(true)
    }
  }
  property bool _groupedRelayoutPending: false
  property bool _splitGroupedRelayoutPending: false
  property string _mainModelShape: "none"
  property string _splitModelShape: "none"
  property var _mainSectionMap: ({})
  property var _splitSectionMap: ({})
  property string _renderedMainGroupKey: "none"
  property string _renderedSplitGroupKey: "none"

  // ------------------------------------------------------------- tree mode
  // Details view can flatten the current folder as an expandable tree. Child
  // sheets are loaded lazily through the normal async listing command and
  // cached per pane; each sheet is bounded so a huge folder cannot stall the
  // view, while the flat projection still lists the whole folder.
  readonly property int treeChildLimit: 300
  readonly property int treeAnimateMax: 200
  readonly property int treeOpenAnimateMax: 120
  readonly property int treeIndentWidth: 14
  readonly property int chevronSize: 14
  readonly property int treeChevronGap: Math.max(4, Math.round(Ui.s * 0.5))
  // Main pane tree state keeps the names the standalone picker used so the
  // two file browsers read alike. The split pane owns a mirrored set.
  property var _treeCache: ({})
  property var _treeExpanded: ({})
  property var _treeTruncated: ({})
  property var _treePages: ({})
  property var _treeLoading: ({})
  property string _treeLoadingPath: ""
  property var _treeQueue: []
  property bool _treeOpening: false
  property string _treeOpeningPath: ""
  property bool _treeOpenFade: false
  property string _treeClosingPath: ""
  property bool _treeModeClosing: false
  property bool _treeHold: false
  property real _treeHoldY: 0
  property int _treeGen: 0
  property int _treeRequestSeq: 0
  property bool _treePrefOn: false
  property string _treeOrderSig: ""
  property string _chevronPath: ""
  property double _chevronAt: 0
  property string _splitChevronPath: ""
  property double _splitChevronAt: 0
  property var _treePrefetchPending: null
  property Item _treeEmptyTipAnchor: null
  property bool _treeEmptyTipOpen: false
  property bool _treeEnsurePendingMain: false
  property bool _treeEnsurePendingSplit: false
  property var _splitTreeCache: ({})
  property var _splitTreeExpanded: ({})
  property var _splitTreeTruncated: ({})
  property var _splitTreePages: ({})
  property var _splitTreeLoading: ({})
  property string _splitTreeLoadingPath: ""
  property var _splitTreeQueue: []
  property bool _splitTreeOpening: false
  property string _splitTreeOpeningPath: ""
  property bool _splitTreeOpenFade: false
  property string _splitTreeClosingPath: ""
  property bool _splitTreeModeClosing: false
  property bool _splitTreeHold: false
  property real _splitTreeHoldY: 0
  property int _splitTreeGen: 0
  property string _splitTreeOrderSig: ""
  readonly property bool treeActive: root._treeModeOn(false)
  readonly property bool splitTreeActive: root._treeModeOn(true)
  // Zoom is split into an immediate display step and a deferred preference
  // write. The adjustment is relative to the stored value, so one wheel burst
  // relayouts now and stores exactly one preference at its end.
  property int _zoomDisplayAdjust: 0
  property int _splitZoomDisplayAdjust: 0
  property real _zoomWheelAccumulator: 0
  readonly property int splitZoom: Math.max(-3, Math.min(6,
    (Number.isFinite(Number(root.prefs.splitZoom))
      ? Number(root.prefs.splitZoom) : Number(root.prefs.zoom) || 0)
    + root._splitZoomDisplayAdjust))
  readonly property bool splitDetailsActive: root.splitViewMode === "details"
  readonly property bool splitListActive: root.splitViewMode === "list"
  readonly property string focusViewMode: root.splitFocused ? root.splitViewMode : root.mainViewMode
  readonly property bool focusSearchActive: root.splitFocused
    ? (root.splitSearchOpen && root.splitQueryMode === "search")
    : (root.searchOpen && root.queryMode === "search")
  readonly property string focusSortKey: root.splitFocused ? root.splitSortKey : root.prefs.sortKey
  readonly property bool splitShowHidden: root.prefs.splitShowHidden === undefined
    ? root.prefs.showHidden === true : root.prefs.splitShowHidden === true
  readonly property bool focusShowHidden: root.splitFocused
    ? root.splitShowHidden : root.prefs.showHidden === true
  property bool showHiddenDevices: false
  property var _deviceRevealKeys: ({})
  property var _deviceRemoveKeys: ({})
  property var hiddenDeviceKeys: Array.isArray(root.prefs.hiddenDevices)
    ? root.prefs.hiddenDevices : []
  readonly property bool modalActive: root.promptReveal > 0.001
    || root.networkDialogReveal > 0.001 || root.bookmarkEditReveal > 0.001
    || root.menuOpen || root.settingsOpen || root.diagnosticsOpen || archiveDialog.visible
    || shredDialog.visible || mountPointDialog.visible
    || openWithPicker.visible || root.printDialog?.visible === true
    || root.bulkRename?.opened === true
  property string _deviceBusyKey: ""
  property int _mountPointRequest: 0
  // Root browsing is a per-tab state. The active tab owns these values; tabs
  // store their own rootPath so a normal tab and a root tab can live side by
  // side without leaking elevation into each other.
  property string _rootBrowsePath: ""
  property string _rootBrowseTarget: ""
  property bool _rootBrowseBusy: false
  property string _splitRootBrowsePath: ""
  property string _splitRootBrowseTarget: ""
  property bool _splitRootBrowseBusy: false
  property string _pendingSelect: ""
  // ShowItems multi-selection pending the listing's settle edge.
  property var _pendingSelectPaths: []
  // Additional tabs requested while this window was still loading.
  property int _pendingNewTabs: 0
  property bool _firstLoad: true
  property bool _listingTracePending: false
  property int _loadGen: 0
  property int _openPathGen: 0
  property string _remotePathProbe: ""
  property int _propertiesGen: 0
  property bool loading: false
  property string loadError: ""
  property int _hoverPathIndex: -1

  // ------------------------------------------------------------- directory
  readonly property var prefs: root.controller.app.prefs
  property var baseEntries: []
  property var searchEntries: []
  property var rows: []
  // The views read this incremental model, while the rest of the window keeps
  // using the plain `rows` array. A streamed batch inserts only its new rows;
  // `model: rows.length` would reset the integer model and rebuild every
  // delegate (and reload every icon) on each batch.
  property ListModel viewModel: ListModel {}
  property ListModel splitViewModel: ListModel {}
  property var _viewModelRows: []
  property var _splitViewModelRows: []
  property var _outputFades: []
  readonly property real _stagedInkOpacity: 0.5
  property string _renderedSplitOrder: ""
  property string dirOwner: ""
  property bool dirInGitRepo: false
  property bool dirWritable: false
  // The backend's own reason when this directory refuses creation; feeds
  // menu disabledTips and the create/paste notices so a greyed action
  // explains itself with the filesystem's words, not a guess.
  property string dirWritableReason: ""
  property real freeBytes: -1
  component ListingPage: QtObject {
    property string cursor: ""
    property string snapshot: ""
    property bool loading: false
    property bool truncated: false

    function adopt(result) {
      cursor = result?.hasMore === true ? String(result.cursor ?? "") : ""
      snapshot = String(result?.snapshot ?? "")
      truncated = result?.truncated === true
      loading = false
    }
  }
  readonly property ListingPage _page: ListingPage {}
  readonly property ListingPage _splitPage: ListingPage {}
  property bool _placesPending: false
  property bool _placesAgain: false
  property bool _placesLoaded: false
  property var places: root.controller.app.places
  property var devices: root.controller.app.devices

  // ------------------------------------------------------------- selection
  property var selectedPaths: []
  // Lossless selection identity, parallel to selectedPaths. A local entry's
  // key is its pathKey; two names that display identically therefore remain
  // two selectable and separately actionable rows. Paths stay for navigation
  // and display; mutations read the keys.
  property var selectedKeys: []
  // External callers can still set selectedPaths directly. Resolve keys
  // from the rows when the caller supplied only display paths.
  property bool _writingSelection: false
  onSelectedPathsChanged: {
    if (root._writingSelection) return
    // Internal selection writers assign the keys as well. Only fill keys for
    // an external path-only assignment, and never guess when the display text
    // is shared by more than one current row.
    const current = root.selectedKeys
    let consistent = current.length === root.selectedPaths.length
    for (let i = 0; consistent && i < current.length; i++) {
      if (String(current[i]) !== String(root.selectedPaths[i])
          && root._knownPaths[String(current[i])] !== root.selectedPaths[i])
        consistent = false
    }
    if (consistent && current.length > 0) return
    const keys = root._keysForPaths(root.selectedPaths,
      root.treeActive && root._displayIndex !== null
        ? root._viewModelRows : root.rows)
    root.selectedKeys = keys
    if (root.selectedKey === "" && keys.length > 0)
      root.selectedKey = keys[keys.length - 1]
  }
  property string selectedPath: ""
  property string selectedKey: ""
  property var _knownPaths: Object.create(null)
  // Exact canonical path -> the one key that owns it. A path with two keys,
  // or a lossy U+FFFD display string, is deliberately absent.
  property var _knownPathKeys: Object.create(null)
  property int anchorIndex: -1
  property string anchorPath: ""
  property string _selectionInfoPath: ""
  property string _selectionInfoKey: ""
  property int _selectionInfoGen: 0
  property int _selectionChildCount: -1
  readonly property var _selectedLookup: {
    const map = Object.create(null)
    const keys = root.selectedKeys
    for (let i = 0; i < keys.length; i++) map[keys[i]] = true
    return map
  }
  function _rowIdentity(row) {
    return Listing.rowIdentity(row)
  }
  function _keysForPaths(paths, rows) {
    return Listing.keysForPaths(paths, rows)
  }
  function _rememberRows(rows) {
    if (!Array.isArray(rows)) return
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]
      if (!row) continue
      const key = String(row.pathKey || row.path || "")
      if (key === "") continue
      row.key = key
      const path = String(row.path ?? "")
      if (root._knownPaths[key] === undefined) root._knownPaths[key] = path
      // A canonical UTF-8 path is an exact current row string, not a lossy
      // display guess. Keep it only while one key owns it; a display string
      // containing U+FFFD is never used to invent an identity.
      if (path !== "" && path.indexOf("\uFFFD") < 0
          && root._knownPathKeys[path] === undefined)
        root._knownPathKeys[path] = key
      else if (root._knownPathKeys[path] !== undefined
               && root._knownPathKeys[path] !== key)
        delete root._knownPathKeys[path]
    }
  }
  function _pruneKnownPaths() {
    const keep = Object.create(null)
    const addRows = rows => {
      for (let i = 0; i < rows.length; i++) {
        const key = root._rowIdentity(rows[i])
        if (key !== "") keep[key] = true
      }
    }
    addRows(root.baseEntries)
    addRows(root.splitBaseEntries)
    addRows(root.searchEntries)
    addRows(root.splitSearchEntries)
    const addTreeRows = cache => {
      const keys = Object.keys(cache ?? {})
      for (let i = 0; i < keys.length; i++) addRows(cache[keys[i]] ?? [])
    }
    if (root.prefs.tree === true) {
      addTreeRows(root._treeCache)
      addTreeRows(root._splitTreeCache)
    }
    const addKeys = keys => {
      for (let i = 0; i < keys.length; i++) keep[String(keys[i])] = true
    }
    addKeys(root.selectedKeys)
    addKeys(root.splitSelectedKeys)
    addKeys(root.clipboardKeys)
    for (const tab of root.tabs) addKeys(tab?.selectedKeys ?? [])
    for (const tab of root.splitTabs) addKeys(tab?.selectedKeys ?? [])
    const next = Object.create(null)
    const nextByPath = Object.create(null)
    for (const key in keep) {
      if (root._knownPaths[key] !== undefined) {
        next[key] = root._knownPaths[key]
        const path = String(next[key])
        if (path !== "" && path.indexOf("\uFFFD") < 0
            && nextByPath[path] === undefined)
          nextByPath[path] = key
        else if (nextByPath[path] !== undefined)
          delete nextByPath[path]
      }
    }
    root._knownPaths = next
    root._knownPathKeys = nextByPath
  }
  function _identityArg(row) {
    if (row === null || row === undefined) return ""
    const key = String(row.pathKey || row.key || "")
    const path = String(row.path ?? "")
    if (key === "" || key === path) return path
    const arg = { path: path, pathKey: key }
    if (String(row.mime ?? "") !== "") arg.mime = String(row.mime)
    return arg
  }
  function _identitySignature(values) {
    return values.map(value => typeof value === "object"
      ? "k:" + String(value?.pathKey ?? "")
      : "p:" + String(value ?? "")).join("\n")
  }
  function _pathForIdentity(identity) {
    // A remote URI or an unkeyed path already is its display identity.
    return root._knownPaths[identity] ?? String(identity ?? "")
  }
  // Cut entries stay visible but wait half-erased until Paste or a new
  // clipboard write, so the cut is legible without a toast.
  readonly property var _cutLookup: {
    const map = Object.create(null)
    if (root.clipboardCut === true) {
      for (let i = 0; i < root.clipboardKeys.length; i++)
        map[String(root.clipboardKeys[i])] = true
    }
    return map
  }
  readonly property var _rowIndex: Listing.indexRows(root.rows)
  readonly property var _splitRowIndex: Listing.indexRows(root.splitRows)
  readonly property var _displayIndex: Listing.indexDisplayRows(root.rows, root._viewModelRows)
  readonly property var _splitDisplayIndex: Listing.indexDisplayRows(root.splitRows, root._splitViewModelRows)

  function _rowForKey(key, split) {
    const wanted = String(key ?? "")
    if (wanted === "") return null
    const map = split ? root._splitDisplayIndex : root._displayIndex
    if (map !== null && map[wanted] !== undefined) {
      const display = split ? root._splitViewModelRows : root._viewModelRows
      const row = display[map[wanted]]
      if (row && row.groupHeader !== true && row.collapsedPlaceholder !== true
          && row.pending !== true)
        return row
    }
    const rowIndex = split ? root._splitRowIndex : root._rowIndex
    const rows = split ? root.splitRows : root.rows
    const at = rowIndex.byKey[wanted]
    return at !== undefined ? (rows[at] ?? null) : null
  }
  function _displayRowsFor(split) {
    return split ? root._splitViewModelRows : root._viewModelRows
  }
  function _rowsForKeys(keys, split) {
    const wanted = Array.isArray(keys) ? keys : []
    if (wanted.length === 0) return []
    const displayMap = split ? root._splitDisplayIndex : root._displayIndex
    if (displayMap !== null) {
      const display = root._displayRowsFor(split)
      // Listing.rowsForKeys expects the row array indexed by these map
      // values, so the display projection and its identity map pair directly.
      const sorted = []
      const indices = []
      const seen = Object.create(null)
      for (let i = 0; i < wanted.length; i++) {
        const index = displayMap[String(wanted[i])]
        if (index === undefined || seen[index] === true) continue
        const row = display[index]
        if (!row || row.groupHeader === true || row.collapsedPlaceholder === true
            || row.pending === true) continue
        seen[index] = true
        indices.push(index)
        sorted.push(row)
      }
      const order = indices.map((index, i) => i)
      order.sort((a, b) => indices[a] - indices[b])
      return order.map(i => sorted[i])
    }
    const rows = split ? root.splitRows : root.rows
    const byKey = (split ? root._splitRowIndex : root._rowIndex).byKey
    return Listing.rowsForKeys(wanted, rows, byKey)
  }
  readonly property var selectedRow: {
    const key = root._rowForKey(root.selectedKey, false)
    if (key !== null) return key
    return root.selectedPath !== "" ? root._rowForPathIn(root.selectedPath, false) : null
  }
  readonly property var _selectedRows: root._rowsForKeys(root.selectedKeys, false)

  readonly property var _splitSelectedLookup: {
    const map = Object.create(null)
    const keys = root.splitSelectedKeys
    for (let i = 0; i < keys.length; i++) map[keys[i]] = true
    return map
  }
  readonly property var splitSelectedRows:
    root._rowsForKeys(root.splitSelectedKeys, true)

  // Navigation, selection feedback, preview and the footer all read one pane
  // at a time. The main pane owns the existing state; the split pane mirrors
  // its shape, and these helpers keep the presentation from caring which one
  // currently has focus.
  readonly property var focusRows: root.splitFocused ? root.splitRows : root.rows
  // One reactive answer to "is there anything to empty". Inside the Trash
  // the live listing owns it; elsewhere the app inventory does, and both
  // follow every trash mutation. Every clear action reads this, so nothing
  // can offer an empty operation or need a "already empty" notice.
  readonly property bool trashHasItems: root.trashOpen
    ? root.baseEntries.length > 0 : root.controller.app.trashEmpty !== true
  readonly property var _pendingRows: root.trashOpen || root.searchOpen ? []
    : root._stagedRows(root.dir, root.prefs.showHidden === true, false)
  readonly property var _splitPendingRows: !root.splitOpen || root.splitSearchOpen ? []
    : root._stagedRows(root.splitDir, root.splitShowHidden, true)
  on_PendingRowsChanged: root._syncRows()
  on_SplitPendingRowsChanged: root._syncSplitRows()
  readonly property string focusDir: root.splitFocused ? root.splitDir : root.dir
  readonly property var focusSelectedPaths: root.splitFocused
    ? root.splitSelectedPaths : root.selectedPaths
  readonly property var focusSelectedKeys: root.splitFocused
    ? root.splitSelectedKeys : root.selectedKeys
  readonly property string focusSelectedPath: root.splitFocused
    ? root.splitSelectedPath : root.selectedPath
  readonly property string focusSelectedKey: root.splitFocused
    ? root.splitSelectedKey : root.selectedKey
  readonly property var focusSelectedRows: root.splitFocused
    ? root.splitSelectedRows : root._selectedRows
  readonly property string _selectedFolderPath: root.focusSelectedRows.length === 1
    && root.focusSelectedRows[0].isDir === true ? root.focusSelectedRows[0].path : ""
  on_SelectedFolderPathChanged: root._refreshSelectionInfo()
  readonly property var focusSelectedRow: {
    const split = root.splitFocused
    const direct = root._rowForKey(root.focusSelectedKey, split)
    return direct ?? root._rowForPathIn(root.focusSelectedPath, split)
  }
  // The preview's animated-image branch: a local GIF row only. Remote
  // URIs and trash entries keep the static thumbnail.
  readonly property bool _previewGifEligible: !root.trashOpen
    && root.focusSelectedRow !== null
    && String(root.focusSelectedRow.path ?? "").startsWith("/")
    && !root._isRemoteUri(root.focusSelectedRow.path)
    && !String(root.focusSelectedRow.path ?? "").includes("\uFFFD")
    && (String(root.focusSelectedRow.mime ?? "").toLowerCase() === "image/gif"
      || /\.gif$/i.test(String(root.focusSelectedRow.path ?? "")))
  readonly property int focusSelectedCount:
    Math.max(root.focusSelectedKeys.length, root.focusSelectedPaths.length)
  readonly property bool focusTrashOpen: !root.splitFocused && root.trashOpen
  readonly property bool focusSearchOpen: root.splitFocused
    ? root.splitSearchOpen : root.searchOpen
  readonly property string focusQueryMode: root.splitFocused
    ? root.splitQueryMode : root.queryMode
  readonly property bool focusFiltering: root.focusSearchOpen
    && root.focusQueryMode === "filter"
  readonly property bool focusSearching: root.splitFocused
    ? root.splitSearching : root.searching
  readonly property bool focusListingPending: root.focusRows.length === 0
    && (root.splitFocused ? root.splitLoading : root.loading || root._firstLoad)
    && (root.splitFocused ? root.splitError : root.loadError) === ""
  readonly property var focusStats: {
    let folders = 0
    let files = 0
    let bytes = 0
    const pending = root.splitFocused ? root._splitPendingRows : root._pendingRows
    const rows = pending.length > 0 ? root.focusRows.concat(pending) : root.focusRows
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].isDir === true) folders++
      else {
        files++
        bytes += Number(rows[i].size) || 0
      }
    }
    return { folders: folders, files: files, bytes: bytes }
  }
  readonly property string focusDirOwner: root.splitFocused
    ? root.splitDirOwner : root.dirOwner
  readonly property real focusFreeBytes: root.splitFocused
    ? root.splitFreeBytes : root.freeBytes

  function _selectionIdentities(split) {
    const keys = split ? root.splitSelectedKeys : root.selectedKeys
    return Array.isArray(keys) ? keys.slice() : []
  }

  function _selectionRows(split) {
    return root._rowsForKeys(root._selectionIdentities(split), split === true)
  }

  function _selectionContainsRow(row, split) {
    if (!row) return false
    const lookup = split === true ? root._splitSelectedLookup : root._selectedLookup
    const identity = root._rowIdentity(row)
    if (identity !== "" && lookup[identity] === true) return true
    // Tree rows can be rebuilt by a sheet load or Git refresh while keeping
    // the same path. Preserve the multi-selection when the clicked row is
    // still one of the selected paths even if its row object changed.
    const path = String(row.path ?? "")
    if (path === "") return false
    const paths = split === true ? root.splitSelectedPaths : root.selectedPaths
    for (let i = 0; i < paths.length; i++) {
      if (String(paths[i] ?? "") === path) return true
    }
    return false
  }

  function _pathRowIndex(path, split) {
    const wanted = String(path ?? "")
    const index = split ? root._splitRowIndex : root._rowIndex
    return wanted === "" ? -1 : index.byPath[wanted] ?? -1
  }

  function _rowForPathIn(path, split) {
    const rows = split ? root.splitRows : root.rows
    const direct = rows[root._pathRowIndex(path, split)]
    if (direct !== undefined) return direct
    const wanted = String(path ?? "")
    if (wanted === "") return null
    const key = root._knownPathKeys[wanted]
    if (key !== undefined) {
      const byKey = root._rowForKey(String(key), split)
      if (byKey !== null) return byKey
    }
    const display = split ? root._splitViewModelRows : root._viewModelRows
    for (let i = 0; i < display.length; i++) {
      const row = display[i]
      if (row && row.groupHeader !== true && row.collapsedPlaceholder !== true
          && String(row.path ?? "") === wanted)
        return row
    }
    return null
  }

  // -------------------------------------------------------------- clipboard
  property var clipboardPaths: []
  property var clipboardKeys: []
  onClipboardPathsChanged: {
    // Clipboard writers may assign paths alone (the system-clipboard handoff
    // and probes do). Fill keys only from an exact current row; a display
    // string with no unique row stays a plain path for the backend to reject.
    let consistent = root.clipboardKeys.length === root.clipboardPaths.length
    for (let i = 0; consistent && i < root.clipboardKeys.length; i++) {
      if (String(root.clipboardKeys[i]) !== String(root.clipboardPaths[i])
          && root._knownPaths[String(root.clipboardKeys[i])] !== root.clipboardPaths[i])
        consistent = false
    }
    if (consistent && root.clipboardKeys.length > 0) return
    root.clipboardKeys = root._keysForPaths(root.clipboardPaths,
      root.treeActive && root._displayIndex !== null
        ? root._viewModelRows : root.rows)
  }
  property bool clipboardCut: false
  // Targets of the last transfer, selected once the destination lists them.
  property var _transferSelectPaths: []
  property string _transferSelectDir: ""
  property int _transferSelectTries: 0
  property Timer _transferSelectTimer: Timer {
    interval: 60
    repeat: true
    onTriggered: root._settleTransferSelection()
  }
  property var _fileConflict: null
  readonly property bool canPaste:
    root.clipboardPaths.length > 0 || root.clipboardKeys.length > 0
  readonly property bool canCreateHere: !root.trashOpen && root.dir !== ""
    && (root.rootBrowseActive || root.dirWritable)
  // Why creation is refused here, in the backend's words. The listing
  // already answered it; guards and disabled menu entries quote it
  // instead of inventing a generic read-only message.
  readonly property string createBlockReason: root.dirWritableReason !== ""
    ? root.dirWritableReason : "This folder is read-only"
  readonly property string splitCreateBlockReason: root.splitDirWritableReason !== ""
    ? root.splitDirWritableReason : "This folder is read-only"

  // ------------------------------------------------------------------ search
  // `searchOpen` means "a query bar owns this pane", not "searching the
  // filesystem". `queryMode` is the single mode state: search dispatches a
  // backend walk, filter applies to the folder rows already in memory.
  property bool searchOpen: false
  property string queryMode: "search"
  property string searchQuery: ""
  property bool searching: false
  property bool searchTruncated: false
  property int _searchGen: 0
  // One progress value drives the path bar's search takeover: the field slides
  // in as the breadcrumbs slide out. An interrupted open or close therefore
  // reverses from the current frame instead of running two competing tweens.
  property real searchReveal: root.searchOpen ? 1 : 0
  Behavior on searchReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  property real splitSearchReveal: root.splitSearchOpen ? 1 : 0
  Behavior on splitSearchReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  property bool splitSearchOpen: false
  property string splitQueryMode: "search"
  property string splitSearchQuery: ""
  property var splitSearchEntries: []
  property bool splitSearching: false
  property bool splitSearchTruncated: false
  property int _splitSearchGen: 0

  // ------------------------------------------------------------------- paths
  // The path bar's mode glyph enters and leaves with the bar. The crumbs bind
  // their inset to this live progress, so the text follows the icon's actual
  // geometry instead of a second tween guessing when it has landed.
  readonly property bool pathModeIconShown: root.trashOpen
    || root._isRemoteUri(root.dir)
  property real pathModeReveal: root.pathModeIconShown ? 1 : 0
  Behavior on pathModeReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  property bool pathEditing: false
  property string pathDraft: ""
  property string pathPane: "main"

  // ------------------------------------------------------------------- menus
  property bool menuOpen: false
  property var _menuEntries: []
  property var _menuTarget: null
  property bool _extractHereAllowed: false
  on_MenuTargetChanged: root._extractHereAllowed = false
  // Discovered file templates. The backend republishes this snapshot with a
  // templatesChanged event when any XDG or KDE template directory changes, so
  // the Create cascade stays live without rescanning folders on menu open.
  property var templates: []
  property bool _templatesLoaded: false
  property int _templatesGen: 0

  // Keep the row alive while the destination check completes so the result
  // can enable it without resetting the pointer's cascade.
  readonly property QtObject _extractHereEntry: QtObject {
    readonly property string label: "Extract here"
    readonly property string icon: "package-open"
    readonly property string payload: "archiveExtractHere"
    readonly property bool enabled: root._extractHereAllowed && !FileManagerBackend.archiveBusy
  }
  readonly property QtObject _extractTrashEntry: QtObject {
    readonly property string label: "Extract & trash archive"
    readonly property string icon: "trash"
    readonly property string payload: "archiveExtractTrash"
    readonly property bool enabled: root._extractHereAllowed && !FileManagerBackend.archiveBusy
  }

  // --------------------------------------------------------------- networks
  property bool networkAvailable: false
  // Assigned only once the reply's rows are in place: a loaded-but-empty
  // signal before them would claim "No known networks" for a frame.
  property bool networkLoaded: false
  property bool _networksPending: false
  property bool _networksAgain: false
  property string _networkBusyKey: ""
  property var networkConnected: []
  property var networkDiscovered: []
  property var networkSchemes: []
  property bool networkDialogOpen: false
  property real networkDialogReveal: 0
  property string networkDialogMode: "add"
  property string networkDialogError: ""
  property string networkDraftId: ""
  property string networkDraftLabel: ""
  property string networkDraftUri: ""
  property string networkDraftUsername: ""
  property string networkDraftPassword: ""
  property string _networkAuthPane: "main"
  property bool bookmarkEditOpen: false
  property real bookmarkEditReveal: 0
  property string _bookmarkEditFrom: ""
  property string bookmarkEditPath: ""
  property string bookmarkEditLabel: ""
  property string bookmarkEditError: ""
  property int _networkExampleIndex: 0
  // Capacity is reported per mounted URI, never inferred. A missing entry
  // leaves the row at its normal height without a meter.
  property var _networkUsage: ({})
  property bool _networkUsagePending: false
  property string _networkUsageSignature: ""

  function _networkUsageFor(row) {
    if (row === null || row === undefined || row.mounted !== true) return null
    return root._networkUsage[root._networkUriKey(row.uri)] ?? null
  }

  function _networkUsageRatio(row) {
    const usage = root._networkUsageFor(row)
    if (usage === null) return -1
    const total = Number(usage.totalBytes)
    const free = Number(usage.freeBytes)
    if (!(total > 0) || !(free >= 0) || free > total) return -1
    return (total - free) / total
  }

  // One batched query per mounted set. Unmounted rows are not probed: GVfs
  // would have to start the backend just to answer a capacity question. The
  // set includes portable transports (MTP/PTP/AFC): they are mounted volumes
  // too, presented by the removable-disk section rather than the network one.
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
    // The poll repeats every few seconds; only a changed mounted set asks the
    // backend again, so an idle sidebar does no filesystem queries.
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

  onNetworkRowsChanged: Qt.callLater(root._refreshNetworkUsage)

  readonly property bool networkEmpty: root.networkLoaded
    && root.networkRows.length === 0
  // The section keeps its informational row on screen from the first frame:
  // while the inventory is being read it says so, and only a loaded empty
  // reply turns it into "No known networks". A blank gap that later grows a
  // row is the startup flicker; this way there is no empty frame at all.
  readonly property bool networkNoticeVisible: root.networkRows.length === 0
  readonly property string networkNoticeLabel: root.networkLoaded
    ? "No known networks" : "Reading networks..."

  // Every live/pinned network row, including portable MTP/PTP/AFC devices.
  // The section viewers below partition this one authoritative list instead of
  // growing separate device models.
  readonly property var allNetworkRows: NetworkDrives.mergeRows(
    Array.isArray(root.prefs.networks) ? root.prefs.networks : [],
    root.networkConnected, root.networkDiscovered,
    function(uri) { return root._locationName(uri) })

  // A portable device is a mounted volume whose transport is a media/device
  // protocol, not a network service. Classification comes from the backend's
  // protocol facts; the label is never consulted.
  function _portableRow(row) {
    return NetworkDrives.portableRow(row)
  }

  readonly property var networkRows:
    root.allNetworkRows.filter(row => !root._portableRow(row))
  // Portable network rows are presented in REMOVABLE DISKS. They keep their
  // URI, mount state and network actions; only their section changes.
  readonly property var portableDevices:
    root.allNetworkRows.filter(row => root._portableRow(row)).map(row =>
      Object.assign({}, row, { removable: true, portable: true,
        path: String(row.uri ?? row.path ?? ""), device: String(row.uri ?? "") }))

  // ------------------------------------------------------------------ prompt
  property bool promptOpen: false
  property var prompt: ({})
  property var closePrompt: null
  property Item _closePromptFocus: null
  readonly property bool displayPromptOpen: root.promptOpen || root.closePrompt !== null
  readonly property var displayPrompt: root.closePrompt ?? root.prompt
  property string promptValue: ""
  property var _unlockDevice: null
  property real promptReveal: 0

  // Disk properties health state. The General facts come from deviceInfo;
  // these fields are fed only by the separate health commands on the Devices
  // lane. Health is read once when the popup opens and again only when the
  // user presses Refresh. Requests are tracked per drive so one drive never
  // has two health requests in flight, while a reply from an older popup
  // generation is discarded without touching the new drive.
  property var _deviceHealth: ({})
  property var _deviceHealthAttributes: []
  property bool _deviceHealthDetailsLoaded: false
  property bool _deviceHealthRefreshing: false
  property bool _deviceHealthBusy: false
  property bool _deviceHealthDetailsPending: false
  property bool _deviceHealthOverviewPending: false
  property string _deviceHealthDetailError: ""
  property string _deviceHealthDevice: ""
  property string _deviceHealthDrive: ""
  property string _deviceHealthFamily: ""
  property string _deviceHealthDriveKey: ""
  property int _deviceHealthGen: 0
  property int _deviceHealthRevision: 0
  property int _deviceHealthTokenSeq: 0
  property var _healthInFlight: ({})

  // ---------------------------------------------------------------- settings
  property bool settingsOpen: false
  property string settingsStartupPath: ""
  property bool diagnosticsOpen: false
  property real diagnosticsReveal: 0
  property bool diagnosticsLoading: false
  property bool diagnosticsLoaded: false
  property bool _diagnosticsPending: false
  property var diagnosticsDaemons: []
  property var diagnosticsGroups: []
  property var diagnosticsSummary: ({})
  property int diagnosticsRevision: 0
  property real thumbnailCacheBytes: -1
  property bool thumbnailCacheBusy: false
  property int _startupPickerId: 0
  // The portal chooser adapter for the startup-folder pick.
  property Chooser startupPicker: Chooser {
    parentWindow: root.window
  }

  property Connections _startupPickerLink: Connections {
    target: root.startupPicker
    function onFinished(id, result) {
      if (id !== root._startupPickerId) return
      root._startupPickerId = 0
      if (result?.response !== 0 || !root.settingsOpen) return
      const folder = String(result.paths?.[0] ?? "")
      if (folder === "") return
      root.settingsStartupPath = folder
      root.controller.app.setPref("startupPath", folder)
      root.controller.app.setPref("startupMode", "path")
    }
  }

  Behavior on diagnosticsReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  onSettingsOpenChanged: {
    if (!root.settingsOpen) root._endDialog("settings")
  }
  onDiagnosticsOpenChanged: root.diagnosticsReveal = root.diagnosticsOpen ? 1 : 0

  Behavior on promptReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  onDisplayPromptOpenChanged: {
    root.promptReveal = root.displayPromptOpen ? 1 : 0
    if (root.displayPromptOpen) root._beginDialog("prompt")
    else root._endDialog("prompt")
  }

  Behavior on networkDialogReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  onNetworkDialogOpenChanged: {
    root.networkDialogReveal = root.networkDialogOpen ? 1 : 0
    if (!root.networkDialogOpen) root._endDialog("network")
  }

  Behavior on bookmarkEditReveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  onBookmarkEditOpenChanged: {
    root.bookmarkEditReveal = root.bookmarkEditOpen ? 1 : 0
    if (!root.bookmarkEditOpen) root._endDialog("bookmark")
  }

  // --------------------------------------------------------------- operation
  // Operation cards belong to the window that started the operation.
  // The tick reads make the binding re-evaluate on every registry or
  // notice replacement in the shared backend.
  readonly property var fileTask: {
    const tick = FileManagerBackend.operationCount
      + Object.keys(FileManagerBackend._operationNotices).length
    return FileManagerBackend.fileTaskFor(root._windowKey)
  }
  readonly property var archiveTask: {
    const tick = FileManagerBackend.operationCount
      + Object.keys(FileManagerBackend._operationNotices).length
    return FileManagerBackend.archiveTaskFor(root._windowKey)
  }
  readonly property bool operationBusy: root.fileTask?.running === true
  readonly property string operationKind: root.fileTask?.kind ?? ""
  readonly property string operationLabel: root._operationTitle(root.fileTask)
  readonly property string operationSummary: root._operationSummary(root.fileTask)
  property string _recentMountDevice: ""

  // ------------------------------------------------------------------ history
  // Undo/redo is session-scoped. Entries are plain records so the stack never
  // holds a live delegate or a backend reply object across a reload.
  property var _undoStack: []
  property var _redoStack: []
  property bool _historyBusy: false
  readonly property int _historyLimit: 50

  function _appendUndo(entry) {
    if (!entry) return
    const stack = root._undoStack.slice()
    stack.push(entry)
    while (stack.length > root._historyLimit) stack.shift()
    root._undoStack = stack
  }

  function _pushUndo(entry) {
    root._appendUndo(entry)
    root._redoStack = []
  }

  function _pushRedo(entry) {
    if (!entry) return
    const stack = root._redoStack.slice()
    stack.push(entry)
    while (stack.length > root._historyLimit) stack.shift()
    root._redoStack = stack
  }

  function _historyPathEligible(path) {
    const text = String(path ?? "")
    return text !== "" && !root._isRemoteUri(text)
      && root._rootOwnerForPath(text) === ""
  }

  // ---------------------------------------------------------- bulk rename
  // The toolbar opens for a local folder with no selection, or for a
  // homogeneous selection of files or folders. In the row menu the entry
  // takes the Rename slot for a multiple selection; a mixed selection has no
  // single Files/Folders scope, so that entry stays dimmed rather than guessed
  // or hidden behind a disabled Rename.
  readonly property var bulkRename: bulkRenameLoader.item
  function _bulkRenameAllowed(pane, requireMultiple) {
    const split = pane === "split"
    if (root.trashOpen) return false
    if (split ? root.splitRootBrowseActive : root.rootBrowseActive) return false
    // Filter rows are children of the pane directory, so the batch rules
    // apply unchanged. A search selection can span folders and has no single
    // batch root.
    if (split ? (root.splitSearchOpen && root.splitQueryMode === "search")
              : (root.searchOpen && root.queryMode === "search")) return false
    const dir = split ? root.splitDir : root.dir
    if (root._isRemoteUri(dir)) return false
    // The listing's writable bit is produced by the backend's effective
    // access check (credentials, ACLs, mount flags, immutable inode), not by
    // ownership or mode arithmetic in QML.
    if (split ? !root.splitDirWritable : !root.dirWritable) return false
    const rows = split ? root.splitSelectedRows : root._selectedRows
    if (rows.length === 0) return requireMultiple !== true
    if (requireMultiple === true && rows.length < 2) return false
    let files = 0
    let folders = 0
    let writable = 0
    for (const row of rows) {
      if (!row || row.broken === true || row.kind === "device") return false
      const path = String(row.path ?? "")
      if (path.charAt(0) !== "/") return false
      const slash = path.lastIndexOf("/")
      if ((slash <= 0 ? "/" : path.slice(0, slash)) !== dir) return false
      if (String(row.pathKey ?? "") === "") return false
      if (row.writable !== false) writable++
      if (row.isDir === true) folders++
      else files++
    }
    if (files > 0 && folders > 0) return false
    // An entirely inaccessible selection has no batch to offer. A partial
    // selection still opens; the backend auto-excludes the inaccessible rows.
    if (writable === 0) return false
    return true
  }

  function _bulkRenameOpen(pane) {
    const split = pane === "split" || (pane === undefined && root.splitFocused && root.splitOpen)
    if (!root._bulkRenameAllowed(split ? "split" : "main", false)) {
      root._showNotice("Bulk rename needs a local folder or a selection of files or folders", true)
      return false
    }
    const rows = split ? root.splitSelectedRows : root._selectedRows
    const keys = split ? root.splitSelectedKeys : root.selectedKeys
    root._beginDialog("bulkRename")
    if (!bulkRenameLoader.active) bulkRenameLoader.active = true
    const surface = root.bulkRename
    if (surface === null) {
      root._endDialog("bulkRename")
      return false
    }
    surface.open({
      root: split ? root.splitDir : root.dir,
      rootKey: split ? root.splitDirKey : root.dirKey,
      selectionKeys: keys.slice(),
      showHidden: split ? root.splitShowHidden : root.prefs.showHidden === true,
      applyTo: rows.length > 0 ? (rows[0].isDir === true ? "folders" : "files") : "both"
    })
    return true
  }

  function _bulkRenameCompleted(renamed, token) {
    // The backend's journal is bounded and may have been retired if the batch
    // was empty; only a real token produces an undo entry.
    if (String(token ?? "") !== "")
      root._pushUndo({ kind: "bulk", token: String(token) })
    root._reloadPaneViews()
    root._refreshSearchWalks()
    if (Number(renamed) > 0) root._showNotice(Number(renamed) === 1
      ? "Renamed 1 item" : "Renamed " + Number(renamed) + " items")
  }

  function _recordRenameHistory(fromPath, toPath) {
    const from = String(fromPath ?? "")
    const to = String(toPath ?? "")
    if (from === "" || to === "" || from === to) return
    if (!root._historyPathEligible(from) || !root._historyPathEligible(to)) return
    root._pushUndo({ kind: "rename", from: from, to: to })
  }

  function _recordTrashHistory(originals, trashed) {
    const paths = Array.isArray(trashed) ? trashed.slice() : []
    if (paths.length === 0) return
    for (let i = 0; i < originals.length; i++) {
      if (!root._historyPathEligible(originals[i])) return
    }
    root._pushUndo({ kind: "trash", originals: originals.slice(), trashed: paths,
      restored: [] })
  }

  function _recordTransferHistory(sources, destination, cut, targets) {
    if (root._historyBusy || !Array.isArray(sources) || !Array.isArray(targets)
        || sources.length === 0 || targets.length !== sources.length) return
    const parent = FilePickerModel.parentPath(sources[0])
    if (!root._historyPathEligible(destination)) return
    for (let i = 0; i < sources.length; i++) {
      const source = String(sources[i] ?? "")
      const target = String(targets[i] ?? "")
      if (source === "" || target === "" || source === target) return
      // An operation that kept both renamed the target: replaying it from the
      // remembered source would no longer land on the remembered target.
      if (FilePickerModel.basename(source) !== FilePickerModel.basename(target)) return
      if (FilePickerModel.parentPath(source) !== parent) return
      if (!root._historyPathEligible(source)
          || !root._historyPathEligible(target)) return
    }
    root._pushUndo({
      kind: "transfer", copy: cut !== true, sources: sources.slice(),
      targets: targets.slice(), destination: String(destination),
      originParent: parent
    })
  }

  function _applyHistory(entry, redo, done) {
    const action = redo ? "redo" : "undo"
    const failText = (error, fallback) => String(error?.message ?? fallback)

    if (entry.kind === "bulk") {
      if (redo) {
        done(false, "A bulk rename cannot be redone from its undo entry")
        return
      }
      root._mutate("bulkRenameUndo", { token: String(entry.token ?? "") }, result => {
        if (result?.failed === true) {
          done(false, String(result.message ?? "Could not undo the bulk rename"))
          return
        }
        done(true, "")
      }, error => done(false, failText(error, "Could not undo the bulk rename")))
      return
    }

    if (entry.kind === "rename") {
      const path = String((redo ? entry.from : entry.to) ?? "")
      const name = FilePickerModel.basename(String((redo ? entry.to : entry.from) ?? ""))
      if (path === "" || name === "") {
        done(false, "Could not " + action + " the rename")
        return
      }
      root._mutate("rename", { path: path, name: name }, result => {
        const actual = String(result?.entry?.path ?? "")
        if (actual !== "") {
          if (redo) entry.to = actual
          else entry.from = actual
        }
        done(true, "")
      }, error => done(false, failText(error, "Could not " + action + " the rename")))
      return
    }

    if (entry.kind === "trash") {
      const paths = Array.isArray(redo ? entry.restored : entry.trashed)
        ? (redo ? entry.restored : entry.trashed).slice() : []
      if (paths.length === 0) {
        done(false, "Could not " + action + " the trash")
        return
      }
      root._mutate(redo ? "trash" : "restoreTrash", { paths: paths }, result => {
        const failed = Array.isArray(result?.failed) ? result.failed : []
        if (result?.cancelled === true) {
          done(false, action.charAt(0).toUpperCase() + action.slice(1) + " cancelled")
          return
        }
        if (failed.length > 0) {
          done(false, String(failed[0]?.message ?? "Could not " + action + " the trash"))
          return
        }
        if (redo) {
          entry.trashed = Array.isArray(result?.trashed) ? result.trashed.slice() : []
          entry.restored = []
        } else {
          entry.restored = Array.isArray(result?.restored) ? result.restored.slice() : []
          entry.trashed = []
        }
        done(true, "")
      }, error => done(false, failText(error, "Could not " + action + " the trash")))
      return
    }

    if (entry.kind === "transfer") {
      if (entry.copy && redo) {
        root._mutate("copy", {
          sources: entry.sources, destination: entry.destination
        }, result => {
          const failed = Array.isArray(result?.failed) ? result.failed : []
          const targets = Array.isArray(result?.targets) ? result.targets : []
          if (result?.cancelled === true) {
            done(false, "Redo cancelled")
            return
          }
          if (failed.length > 0 || targets.length !== entry.sources.length) {
            done(false, String(failed[0]?.message ?? "Could not redo the copy"))
            return
          }
          entry.targets = targets.slice()
          done(true, "")
        }, error => done(false, failText(error, "Could not redo the copy")))
        return
      }
      if (entry.copy) {
        const targets = Array.isArray(entry.targets) ? entry.targets : []
        if (targets.length === 0) {
          done(false, "Could not undo the copy")
          return
        }
        root._mutate("trash", { paths: targets }, result => {
          const failed = Array.isArray(result?.failed) ? result.failed : []
          if (result?.cancelled === true) {
            done(false, "Undo cancelled")
            return
          }
          if (failed.length > 0) {
            done(false, String(failed[0]?.message ?? "Could not undo the copy"))
            return
          }
          done(true, "")
        }, error => done(false, failText(error, "Could not undo the copy")))
        return
      }
      const sources = Array.isArray(redo ? entry.sources : entry.targets)
        ? (redo ? entry.sources : entry.targets).slice() : []
      const destination = redo ? entry.destination : entry.originParent
      if (sources.length === 0) {
        done(false, "Could not " + action + " the move")
        return
      }
      root._mutate("move", { sources: sources, destination: destination }, result => {
        const failed = Array.isArray(result?.failed) ? result.failed : []
        const targets = Array.isArray(result?.targets) ? result.targets : []
        if (result?.cancelled === true) {
          done(false, action.charAt(0).toUpperCase() + action.slice(1) + " cancelled")
          return
        }
        if (failed.length > 0 || targets.length !== sources.length) {
          done(false, String(failed[0]?.message ?? "Could not " + action + " the move"))
          return
        }
        if (redo) entry.targets = targets.slice()
        else entry.sources = targets.slice()
        done(true, "")
      }, error => done(false, failText(error, "Could not " + action + " the move")))
      return
    }

    done(false, "Could not " + action + " this action")
  }

  readonly property bool historyShortcutAvailable: !root.modalActive && !root.pathEditing
    && root.renamingPath === "" && !searchField.focused && !splitSearchField.focused
    && !root._dragActive

  function _undo() {
    if (root._historyBusy || FileManagerBackend.busy || !root.historyShortcutAvailable) return
    if (root._undoStack.length === 0) return
    const stack = root._undoStack.slice()
    const entry = stack.pop()
    root._undoStack = stack
    root._historyBusy = true
    root._applyHistory(entry, false, function(ok, message) {
      root._historyBusy = false
      if (ok) {
        // A bulk rename's journal is consumed by the undo and cannot be
        // replayed forward from the same record.
        if (entry.kind !== "bulk") root._pushRedo(entry)
        root._reloadPaneViews()
        root._refreshSearchWalks()
      } else {
        root._undoStack = root._undoStack.concat([entry])
        root._showNotice(String(message ?? "") !== "" ? String(message)
          : "Could not undo", true)
      }
    })
  }

  function _redo() {
    if (root._historyBusy || FileManagerBackend.busy || !root.historyShortcutAvailable) return
    if (root._redoStack.length === 0) return
    const stack = root._redoStack.slice()
    const entry = stack.pop()
    root._redoStack = stack
    root._historyBusy = true
    root._applyHistory(entry, true, function(ok, message) {
      root._historyBusy = false
      if (ok) {
        root._appendUndo(entry)
        root._reloadPaneViews()
        root._refreshSearchWalks()
      } else {
        root._redoStack = root._redoStack.concat([entry])
        root._showNotice(String(message ?? "") !== "" ? String(message)
          : "Could not redo", true)
      }
    })
  }

  // ------------------------------------------------------------------ notice
  //
  // The notice pile. A card is one notification: a running operation, the
  // same operation settled, or a plain text notice. Entries are oldest first,
  // which is also top to bottom, and the cards are placed from the pile's
  // bottom-right anchor by their own `y` - so a newcomer takes the bottom slot
  // and the older cards move up as the stack grows. Not a Column: a Column
  // assigns its children's y itself and would swallow the shift.
  //
  // Entries are QObjects rather than plain records because a running card has
  // to follow the task the backend replaces on every progress event without
  // rebuilding the delegate that draws it.
  component NoticeEntry: QtObject {
    property int noticeId: 0
    // The task this card reports; null for a plain text notice.
    property var task: null
    property string slot: ""
    property string text: ""
    property bool failed: false
    // True once the card has nothing left to report and its dwell runs.
    property bool settled: false
    // Milliseconds before the card leaves; 0 keeps it up until the backend
    // clears it, which is what a conflict or a password prompt needs.
    property int dwellMs: 0
    // A prompt is tied to a backend notice rather than to a task that is gone.
    property bool prompt: false
    property bool leaving: false
    property bool hovered: false
    property real cardHeight: 0
  }

  // The root has no default property, so the factory has to be held by one.
  property Component noticeEntryComp: Component {
    NoticeEntry {}
  }

  property var notices: []
  property var _noticeRowsApplied: []
  property int _noticeSeq: 0
  property var _noticeYById: ({})

  // The stack's numbers: the gap between cards, the beat every card motion
  // runs on (the shell's notification pile uses the same slow + fast span),
  // and the fallback that drops a card whose fade edge was missed.
  readonly property int noticeGap: 6
  readonly property int noticeMotionMs: Ui.slowMs + Ui.fastMs
  readonly property int noticeExitMs: root.noticeMotionMs + Ui.fastMs

  // The newest text notice, kept for the callers that read it as one value.
  property string notice: ""
  property bool noticeError: false
  readonly property string toastText: root.operationLabel || root.notice
  readonly property real toastPercent: Math.max(0, root._operationFraction(root.fileTask))
  readonly property string toastStats: root._operationStats(root.fileTask)
  readonly property string toastStatsRich: root._accentCounts(root.toastStats)
  readonly property string operationSummaryRich: root._accentCounts(root.operationSummary)

  // A settled card earns time from the text it now carries. Active progress
  // never expires, prompts stay until the backend clears them, and a
  // replacement recomputes this once at the settle edge rather than on every
  // progress update.
  function _noticeDwellForTask(task): int {
    if (!task) return NotificationTimeout.MIN_MS
    if (task.conflict !== undefined || task.retry !== undefined) return 0
    return NotificationTimeout.readingMs({
      title: root._operationTitle(task),
      lines: [root._operationStats(task), root._operationSummary(task)],
      importance: task.failed === true ? "error"
        : task.cancelled === true ? "cancelled" : "normal"
    })
  }

  // A card follows the operation it was opened for by the backend's token, not
  // by the key object: a task travels through a signal argument and a
  // createObject seed, and both marshal JS objects by value.
  function _noticeEntryFor(task) {
    if (!task || task.token === undefined) return null
    for (let i = 0; i < root.notices.length; i++) {
      const entry = root.notices[i]
      if (entry && entry.task && entry.task.token === task.token) return entry
    }
    return null
  }

  function _addNotice(props): var {
    if (!noticeRows) return null
    root._noticeSeq++
    const entry = noticeEntryComp.createObject(root, Object.assign(
      { noticeId: root._noticeSeq }, props))
    if (!entry) return null
    root.notices = root.notices.concat([entry])
    root._syncNoticeRows()
    root._rebuildNoticeY()
    return entry
  }

  function _releaseNotice(entry): void {
    if (!entry || entry.leaving) return
    entry.leaving = true
  }

  function _removeNotices(gone): void {
    if (!gone || gone.length === 0) return
    const keep = []
    for (let i = 0; i < root.notices.length; i++) {
      const entry = root.notices[i]
      if (gone.indexOf(entry) < 0) keep.push(entry)
    }
    root.notices = keep
    root._syncNoticeRows()
    root._rebuildNoticeY()
    Qt.callLater(function () {
      for (let i = 0; i < gone.length; i++) {
        try { gone[i].destroy() } catch (e) {}
      }
    })
  }

  function _dropNotice(entry): void {
    root._removeNotices([entry])
  }

  // A window opened while work is already running missed every lifecycle
  // signal: seed the pile from the backend's live tasks so their cards are
  // there from the first frame.
  function _seedNoticePile(): void {
    const live = [FileManagerBackend.fileTask, FileManagerBackend.archiveTask]
    for (let i = 0; i < live.length; i++) {
      const task = live[i]
      if (!task || !task.slot || task.running !== true || task.notified !== true) continue
      if (root._noticeEntryFor(task)) continue
      root._addNotice({ task: task, slot: String(task.slot) })
    }
  }

  // Prompt cards follow the backend notice they belong to: a discarded
  // conflict or an answered password has no card left to explain.
  function _dropPromptNotices(slot): void {
    const gone = []
    for (let i = 0; i < root.notices.length; i++) {
      const entry = root.notices[i]
      if (entry && entry.prompt && entry.slot === slot) gone.push(entry)
    }
    root._removeNotices(gone)
  }

  function _dropTextNotices(): void {
    const gone = []
    for (let i = 0; i < root.notices.length; i++) {
      const entry = root.notices[i]
      if (entry && entry.task === null && !entry.prompt) gone.push(entry)
    }
    root._removeNotices(gone)
  }

  // One row per card, mirrored row-wise: a surviving delegate keeps its
  // identity, and therefore its slide, when another card arrives or leaves.
  function _syncNoticeRows(): void {
    if (!noticeRows) return
    const want = root.notices
    const have = root._noticeRowsApplied.slice()
    for (let i = have.length - 1; i >= 0; i--) {
      if (want.indexOf(have[i]) >= 0) continue
      noticeRows.remove(i)
      have.splice(i, 1)
    }
    for (let i = 0; i < want.length; i++) {
      if (have[i] === want[i]) continue
      const from = have.indexOf(want[i])
      if (from < 0) {
        noticeRows.insert(i, { entry: want[i] })
        have.splice(i, 0, want[i])
        continue
      }
      noticeRows.move(from, i, 1)
      have.splice(from, 1)
      have.splice(i, 0, want[i])
    }
    root._noticeRowsApplied = have
  }

  // The stack's geometry: each card's offset upward from the pile's bottom
  // anchor, keyed by noticeId. Rebuilt eagerly from the only two writers of
  // its inputs (the entry list and a card height), never from the read path -
  // `y` is a binding, and a write there would loop it.
  function _rebuildNoticeY(): void {
    const byId = {}
    let offset = 0
    for (let i = root.notices.length - 1; i >= 0; i--) {
      const entry = root.notices[i]
      if (!entry) continue
      const h = Number(entry.cardHeight) || 0
      byId[entry.noticeId] = -(offset + h)
      offset += h + root.noticeGap
    }
    root._noticeYById = byId
  }

  function _noticeY(entry): real {
    if (!entry) return 0
    const y = root._noticeYById[entry.noticeId]
    return y === undefined ? 0 : Number(y)
  }

  function _noteNoticeHeight(entry, height): void {
    if (!entry) return
    const h = Number(height) || 0
    if (entry.cardHeight === h) return
    entry.cardHeight = h
    root._rebuildNoticeY()
  }

  // The pile's inputs come from the backend rather than from the two slot
  // properties the single card used to read: every task gets its own card,
  // and a task that settles keeps the card it already had.
  // Cards are presentation owned by the window whose operation they
  // report; a sibling window's work never cards here. Unowned tasks
  // (direct backend callers) fall back to every window, matching the
  // backend's busyFor rule.
  function _noticeMine(task) {
    return !task?.owner || task.owner === root._windowKey
  }

  property Connections _noticeTasks: Connections {
    target: FileManagerBackend

    function onTaskStarted(task) {
      if (!task || !task.slot || task.notified !== true || !root._noticeMine(task)) return
      if (root._noticeEntryFor(task)) return
      const slot = String(task.slot)
      if (slot === "archive") root._dropPromptNotices(slot)
      root._addNotice({ task: task, slot: slot })
    }

    function onTaskUpdated(task) {
      if (!root._noticeMine(task)) return
      const entry = root._noticeEntryFor(task)
      if (entry) {
        entry.task = task
        return
      }
      // A window constructed after the operation was promoted missed its
      // start signal. Adopt the eligible task on its next update.
      if (task?.notified === true && task.slot) {
        root._addNotice({ task: task, slot: String(task.slot) })
      }
    }

    function onTaskFinished(task) {
      if (!root._noticeMine(task)) return
      const entry = root._noticeEntryFor(task)
      if (entry) root._releaseNotice(entry)
    }

    function onNoticeSettled(notice, slot) {
      if (!notice || !root._noticeMine(notice)) return
      const prompt = notice.conflict !== undefined || notice.retry !== undefined
      const entry = root._noticeEntryFor(notice)
      if (entry) {
        entry.task = notice
        entry.settled = true
        entry.prompt = prompt
        entry.dwellMs = root._noticeDwellForTask(notice)
        return
      }
      root._addNotice({
        task: notice,
        slot: String(slot),
        settled: true,
        prompt: prompt,
        dwellMs: root._noticeDwellForTask(notice)
      })
    }

    function onNoticeCleared(slot, owner) {
      if (owner && owner !== root._windowKey) return
      root._dropPromptNotices(String(slot))
    }
  }

  // --------------------------------------------------------------- geometry
  // The full path, never shortened by a fixed segment count. Whether it is
  // shown whole is decided by the live strip width: the hidden measuring row
  // reports what the crumbs need, and the visible list only collapses when
  // that genuinely exceeds the field.
  readonly property var _fullBreadcrumbs: root.trashOpen
    ? [{ label: "Trash", path: "trash:", ellipsis: false }]
    : root._buildCrumbs(root.dir, root.rootBrowseActive)
  readonly property var _splitFullBreadcrumbs: root._buildCrumbs(root.splitDir,
    root.splitRootBrowseActive, root._splitRootBrowsePath)
  readonly property var breadcrumbs: Listing.fitCrumbs(root._fullBreadcrumbs,
    root._pathBarFullWidth, root._pathBarWidth)
  readonly property var splitBreadcrumbs: Listing.fitCrumbs(root._splitFullBreadcrumbs,
    root._splitPathBarFullWidth, root._splitPathBarWidth)
  // The full location each path field shows, including the real path while
  // browsing as root. The ellipsis crumb shows this in its tooltip.
  readonly property string _pathBarFullPath: root.trashOpen ? "trash:"
    : (root.rootBrowseActive
      ? root._displayPath(root.dir, root._rootBrowsePath) : root.dir)
  readonly property string _splitPathBarFullPath: root.splitRootBrowseActive
    ? root._displayPath(root.splitDir, root._splitRootBrowsePath) : root.splitDir
  property real _pathBarWidth: 0
  property real _pathBarFullWidth: 0
  property real _splitPathBarWidth: 0
  property real _splitPathBarFullWidth: 0
  readonly property bool detailsActive: root.mainViewMode === "details"
  readonly property bool listActive: root.mainViewMode === "list"
  readonly property int zoom: Math.max(-3, Math.min(6,
    (Number(root.prefs.zoom) || 0) + root._zoomDisplayAdjust))
  // The zoom-derived row metrics are the shared FileListLayout
  // formulas (the picker sizes its rows and details header from the
  // same functions); this window supplies its zoom steps. Search
  // results keep the File Manager's denser fixed pitch instead.
  readonly property int viewFont: FileListLayout.viewFont(Ui.fontS, root.zoom)
  readonly property int rowHeight: root.searchOpen && root.queryMode === "search"
    ? 38 : FileListLayout.rowHeight(root.zoom)
  readonly property int rowIconSize: FileListLayout.rowIconSize(root.zoom)
  readonly property real cellWidth: Layout.cellWidth(root.zoom)
  // Icon cells reserve three lines of filename under the artwork. The slot
  // is fixed, so every tile keeps the same footprint at a given zoom.
  readonly property real cellHeight: Layout.cellHeight(root.zoom)
  // Tree mode's disclosure slot eases in and out instead of changing the
  // table geometry in one frame.
  property real treeChevronWidth: root.treeActive ? root.chevronSize : 0
  Behavior on treeChevronWidth {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  property real splitTreeChevronWidth: root.splitTreeActive ? root.chevronSize : 0
  Behavior on splitTreeChevronWidth {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }
  readonly property real treeChevronSlotWidth: root.treeChevronWidth <= 0 ? 0
    : root.treeChevronWidth * (root.chevronSize + root.treeChevronGap)
      / root.chevronSize
  readonly property real splitTreeChevronSlotWidth: root.splitTreeChevronWidth <= 0 ? 0
    : root.splitTreeChevronWidth * (root.chevronSize + root.treeChevronGap)
      / root.chevronSize
  // A single pane needs enough room for seven reference columns; the window
  // surface derives its minimum width from the same geometry.
  readonly property real minimumGridWidth:
    Layout.minimumWindowWidth(root.leftMargin)
  // A conventional list flows top-to-bottom in columns, so each column is
  // sized from the longest name it shows instead of truncating every row.
  // Sampling bounds the measurement on huge folders; the cap keeps one
  // pathological name from pushing every other column off screen.
  property FontMetrics listMetrics: FontMetrics {
    font.family: Ui.fontFamily
    font.pixelSize: root.viewFont
  }
  property FontMetrics splitListMetrics: FontMetrics {
    font.family: Ui.fontFamily
    font.pixelSize: root.splitViewFont
  }
  // The conventional list sizes its columns from the names it shows, which is
  // a shaping pass over up to 600 strings. That work is only a property of a
  // pane that is actually presenting the list: a hidden view must not measure
  // anything, and an unrelated preference write (a zoom step included) must
  // not repeat a measurement whose inputs did not move. The memo below keys
  // the result on the listing object, font and icon size, which are exactly
  // the inputs the width is derived from.
  readonly property bool listColumnsPresented: root.listActive || root.splitListActive
  readonly property var _listColumnMemo: ({})
  readonly property var _splitListColumnMemo: ({})

  function _listColumnMeasurement(memo, rows, metrics, icon, gap) {
    const font = metrics.font
    if (memo.rows === rows && memo.family === font.family
        && memo.size === font.pixelSize && memo.icon === icon && memo.gap === gap)
      return memo
    const sample = Math.min(rows.length, 600)
    let widest = 0
    for (let i = 0; i < sample; i++)
      widest = Math.max(widest, metrics.advanceWidth(String(rows[i]?.name ?? "")))
    return { rows, family: font.family, size: font.pixelSize, icon, gap,
      width: FileListLayout.columnWidth(widest, font.pixelSize, icon, gap) }
  }

  // Publish the measurement inputs along with the width so an equal width
  // still records a new listing. Hidden views keep their last measurement.
  readonly property var _listColumnMeasure: root.listActive
    ? root._listColumnMeasurement(root._listColumnMemo, root.rows,
        root.listMetrics, root.rowIconSize, Ui.s) : null
  on_ListColumnMeasureChanged: {
    if (root._listColumnMeasure !== null)
      Object.assign(root._listColumnMemo, root._listColumnMeasure)
  }
  readonly property real listColumnWidth: root._listColumnMeasure?.width ?? 190
  readonly property var _splitListColumnMeasure: root.splitListActive
    ? root._listColumnMeasurement(root._splitListColumnMemo, root.splitRows,
        root.splitListMetrics, root.splitRowIconSize, Ui.s) : null
  on_SplitListColumnMeasureChanged: {
    if (root._splitListColumnMeasure !== null)
      Object.assign(root._splitListColumnMemo, root._splitListColumnMeasure)
  }
  readonly property real splitListColumnWidth: root._splitListColumnMeasure?.width ?? 190
  readonly property int splitViewFont: FileListLayout.viewFont(Ui.fontS, root.splitZoom)
  readonly property int splitRowHeight: root.splitSearchOpen
    && root.splitQueryMode === "search" ? 38 : FileListLayout.rowHeight(root.splitZoom)
  readonly property int splitRowIconSize: FileListLayout.rowIconSize(root.splitZoom)
  readonly property real splitCellWidth: Layout.cellWidth(root.splitZoom)
  readonly property real splitCellHeight: Layout.cellHeight(root.splitZoom)
  // The width Behaviors stay off until the first frame is swapped: arming
  // them earlier replayed boot as a slide from the defaults, and tying them
  // to the first listing left every later toggle instant when a load never
  // landed.
  property bool _paneMotionReady: false
  property real _previewResizeSceneX: 0
  property real _previewResizeStartWidth: 256
  property int _bookmarkDropIndex: -1
  property real _bookmarkDropLineY: -1
  property string _bookmarkNewPath: ""
  property string _bookmarkRemovePath: ""
  // 120 is the floor, not the width: the name column also absorbs the
  // leftover of a wider viewport. A larger value makes the table wider than
  // the viewport and scrolls horizontally, which is what dragging its border
  // to the right does.
  property int nameColumnWidthPref: 120
  // Starting widths are the shared FileListLayout fallbacks; the
  // persisted prefs and column drags overwrite them below.
  property int sizeColumnWidth: FileListLayout.detailColumnWidth("size")
  property int typeColumnWidth: FileListLayout.detailColumnWidth("type")
  property int pathColumnWidth: FileListLayout.detailColumnWidth("path")
  property int modifiedColumnWidth: FileListLayout.detailColumnWidth("modified")
  property int gitColumnWidth: FileListLayout.detailColumnWidth("git")
  property int permissionsColumnWidth: FileListLayout.detailColumnWidth("permissions")
  property int octalColumnWidth: FileListLayout.detailColumnWidth("octal")
  property int ownerColumnWidth: FileListLayout.detailColumnWidth("owner")
  property int groupColumnWidth: FileListLayout.detailColumnWidth("group")
  property int createdColumnWidth: FileListLayout.detailColumnWidth("created")
  readonly property var detailColumnDefs: [
    { key: "size", label: "Size", alignRight: true },
    { key: "type", label: root.trashOpen ? "Original location" : "Type", alignRight: false },
    { key: "path", label: "Path", alignRight: false },
    { key: "modified", label: root.trashOpen ? "Deleted" : "Modified", alignRight: false },
    { key: "git", label: "Git", alignRight: false },
    { key: "permissions", label: "Permissions", alignRight: false },
    { key: "octal", label: "Octal", menuLabel: "Octal permissions", alignRight: false },
    { key: "owner", label: "Owner", alignRight: false },
    { key: "group", label: "Group", alignRight: false },
    { key: "created", label: "Created", alignRight: false }
  ]
  readonly property var visibleDetailColumns: {
    const shown = root.prefs.columnVisible ?? ({})
    const order = Array.isArray(root.prefs.columnOrder) ? root.prefs.columnOrder : []
    const rank = {}
    for (let i = 0; i < order.length; i++) rank[order[i]] = i
    const columns = root.detailColumnDefs.filter(column =>
      shown[column.key] !== false
      && (column.key !== "git" || root.gitColumnAllowed))
    columns.sort((a, b) => {
      const ra = rank[a.key] === undefined ? 1000000 : rank[a.key]
      const rb = rank[b.key] === undefined ? 1000000 : rank[b.key]
      return ra === rb ? root.detailColumnDefs.indexOf(a) - root.detailColumnDefs.indexOf(b)
        : ra - rb
    })
    return columns
  }
  readonly property bool gitSignsEnabled: root.prefs.gitSigns === true
  readonly property bool gitRepoContext: root.dirInGitRepo
    || (root.splitOpen && root.splitDirInGitRepo)
  readonly property bool gitColumnAllowed: root.gitSignsEnabled && root.gitRepoContext
  readonly property bool gitColumnVisible: root.visibleDetailColumns
    .some(column => column.key === "git")
  readonly property real detailsColumnsWidth: {
    let width = 0
    for (let i = 0; i < root.visibleDetailColumns.length; i++)
      width += root._detailColumnWidth(root.visibleDetailColumns[i].key)
    return width
  }
  readonly property int detailColumnGaps: root.visibleDetailColumns.length + 1
  readonly property real viewWidth: Math.max(1, listingArea.width - 2 * Ui.s)
  readonly property int _nameColumnFloor: Math.max(120, root.nameColumnWidthPref)
  readonly property real tableWidth: Math.max(root.viewWidth,
    16 + root.rowIconSize + root.treeChevronSlotWidth + root._nameColumnFloor
      + root.detailsColumnsWidth + root.detailColumnGaps * Ui.s)
  readonly property real rowWidth: root.tableWidth
  readonly property int nameColumnWidth: Math.max(root._nameColumnFloor,
    root.tableWidth - 16 - root.rowIconSize - root.treeChevronSlotWidth
      - root.detailsColumnsWidth - root.detailColumnGaps * Ui.s)
  // Entries lay out at the pane's settled width, never the animated one: the
  // pane reveals by clipping, so rows keep their final columns instead of
  // reflowing on every frame of the open or close.
  readonly property real splitViewWidth: Math.max(1,
    root.splitActiveWidth - root.leftMargin - root.rightMargin)
  readonly property real splitTableWidth: Math.max(root.splitViewWidth,
    16 + root.splitRowIconSize + root.splitTreeChevronSlotWidth + root._nameColumnFloor
      + root.detailsColumnsWidth + root.detailColumnGaps * Ui.s)
  readonly property int splitNameColumnWidth: Math.max(root._nameColumnFloor,
    root.splitTableWidth - 16 - root.splitRowIconSize - root.splitTreeChevronSlotWidth
      - root.detailsColumnsWidth - root.detailColumnGaps * Ui.s)
  readonly property real leftMargin: Ui.s
  readonly property real rightMargin: Ui.s
  readonly property bool use12h: TimeFormat.use12h

  property real _columnStartX: 0
  property int _columnStartWidth: 0
  property string _columnKey: ""
  property real _resizeSceneX: 0
  property real _resizeStartWidth: 202
  // A press the context menu's dismissal net owned is not a file-view press.
  // Qt's window-wide double-click detector counts it anyway, so the next
  // press that arrives as a double-click must not run the empty-space action.
  property bool _dismissClickPending: false
  property bool _rubberActive: false
  property real _rubberStartX: 0
  property real _rubberStartY: 0
  property real _rubberX: 0
  property real _rubberY: 0
  property bool _splitRubberActive: false
  property real _splitRubberStartX: 0
  property real _splitRubberStartY: 0
  property real _splitRubberX: 0
  property real _splitRubberY: 0
  property var _dragCandidatePaths: []
  property var _dragPaths: []
  property string _dragSourcePane: ""
  property string _dragDropPane: ""
  // The folder row under the pointer: the authoritative drop destination.
  // The pane field keeps two panes holding the same path from both
  // highlighting.
  property string _dragDropFolder: ""
  property string _dragDropFolderPane: ""
  property bool _dragCopyMode: false
  property string _dragPath: ""
  property string _dragName: ""
  property string _dragIcon: "file"
  property bool _dragIsDir: false
  property real _dragPressX: 0
  property real _dragPressY: 0
  property real _dragContentX: 0
  property real _dragContentY: 0
  property bool _dragActive: false
  property bool _bookmarkDragHot: false
  property string _dragTabPane: ""
  property string _dragTabId: ""
  property string _dragTabDir: ""
  readonly property string _dragLabel: {
    const count = root._dragPaths.length
    const action = root._dragCopyMode ? "Copy" : "Move"
    const amount = action + (count > 1 ? " " + count + " items" : "")
    if (root._dragDropFolder !== "") {
      const name = FilePickerModel.basename(root._dragDropFolder)
      return amount + " to " + (name !== "" ? name : root._dragDropFolder)
    }
    if (root._dragDropPane !== "")
      return amount + " to " + (root._dragDropPane === "split"
        ? "right pane" : "left pane")
    return root._dragName !== "" ? root._dragName
      : count > 1 ? count + " items" : ""
  }

  function _detailColumnWidth(key) {
    if (key === "size") return root.sizeColumnWidth
    if (key === "type") return root.typeColumnWidth
    if (key === "path") return root.pathColumnWidth
    if (key === "modified") return root.modifiedColumnWidth
    if (key === "git") return root.gitColumnWidth
    if (key === "permissions") return root.permissionsColumnWidth
    if (key === "octal") return root.octalColumnWidth
    if (key === "owner") return root.ownerColumnWidth
    if (key === "group") return root.groupColumnWidth
    return root.createdColumnWidth
  }

  readonly property var orderedDevices: {
    const order = Array.isArray(root.prefs.deviceOrder) ? root.prefs.deviceOrder : []
    const rank = {}
    for (let i = 0; i < order.length; i++) rank[order[i]] = i
    const indexed = root.devices.map((device, index) => ({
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
  readonly property bool rootBrowseActive: root._rootBrowsePath !== ""
    && (root.dir === root._rootBrowsePath
      || root.dir.startsWith(root._rootBrowsePath + "/"))
  readonly property bool splitRootBrowseActive: root._splitRootBrowsePath !== ""
    && (root.splitDir === root._splitRootBrowsePath
      || root.splitDir.startsWith(root._splitRootBrowsePath + "/"))
  readonly property string rootDisplayPath: {
    if (!root.rootBrowseActive) return ""
    const rel = root.dir.substring(root._rootBrowsePath.length)
    return rel === "" ? "/" : rel
  }
  readonly property string splitDisplayPath: {
    if (!root.splitRootBrowseActive) return ""
    const rel = root.splitDir.substring(root._splitRootBrowsePath.length)
    return rel === "" ? "/" : rel
  }

  // The backend exposes one private virtual root for its GVfs admin mount, so
  // every root tab shares that mount. A tab still owns whether it uses it.
  function _rootOwnerForPath(path) {
    const text = String(path ?? "")
    const bases = [root._rootBrowsePath, root._splitRootBrowsePath]
    for (let i = 0; i < bases.length; i++) {
      const base = String(bases[i] ?? "")
      if (base !== "" && (text === base || text.startsWith(base + "/")))
        return base
    }
    return ""
  }

  // A new tab starts unprivileged even when it is opened from a root tab.
  // Convert the private admin path to the real folder it represents instead
  // of letting elevation leak across tabs.
  function _unrootedLocation(path) {
    const text = String(path ?? "")
    const owner = root._rootOwnerForPath(text)
    return owner !== "" ? root._displayPath(text, owner) : text
  }

  // Paths shown to the user while browsing as root are the real filesystem
  // paths, not the backend's private virtual root.
  function _displayPath(path, rootPath) {
    const raw = String(path ?? "")
    const base = String(rootPath ?? root._rootBrowsePath)
    if (base !== "" && (raw === base || raw.startsWith(base + "/"))) {
      const rel = raw.substring(base.length)
      return rel === "" ? "/" : rel
    }
    return raw
  }

  // Bookmarks are always local folders. The row shows that folder icon and
  // keeps a separate star on its right as the remove action.
  function _bookmarkIcon(bookmark) {
    return "file-folder"
  }

  // The section mirrors the GTK bookmark file. A folder can also be an XDG
  // place; hiding that bookmark because Places shows the same path would drop
  // its row, its remove star and its reorder slot from this section. The file
  // picker still merges Places and bookmarks into one list, so it dedupes
  // there instead. Repeated GTK lines for one path collapse to one row.
  readonly property var bookmarkedRows: {
    const out = []
    const seen = {}
    for (let i = 0; i < root.bookmarksStore.bookmarks.length; i++) {
      const bookmark = root.bookmarksStore.bookmarks[i]
      if (bookmark.local !== true || bookmark.path === "") continue
      const path = FilePickerModel.normalizePath(bookmark.path)
      if (seen[path] === true) continue
      seen[path] = true
      out.push(bookmark)
    }
    return out
  }

  Component.onCompleted: {
    if (root.controller === null) root._standaloneWindow = standalone.createObject(root)
    root.showHiddenDevices = root.controller.app.prefs.showHiddenDevices === true
    root.nameColumnWidthPref = root.controller.app.prefs.columns.name
    root.sizeColumnWidth = root.controller.app.prefs.columns.size
    root.typeColumnWidth = root.controller.app.prefs.columns.type
    root.pathColumnWidth = root.controller.app.prefs.columns.path
    root.modifiedColumnWidth = root.controller.app.prefs.columns.modified
    root.gitColumnWidth = root.controller.app.prefs.columns.git
    root.permissionsColumnWidth = root.controller.app.prefs.columns.permissions
    root.octalColumnWidth = root.controller.app.prefs.columns.octal
    root.ownerColumnWidth = root.controller.app.prefs.columns.owner
    root.groupColumnWidth = root.controller.app.prefs.columns.group
    root.createdColumnWidth = root.controller.app.prefs.columns.created
    // Printing has no blocking role in construction. root.controller.app.show
    // already queued its read on the backend's independent Print lane, so a
    // cold cupsd or a slow queue never delays a frame; that read just gives
    // the first context menu an answer instead of growing one live.
    root._treePrefOn = root.prefs.tree === true
    root.adoptRequest()
    root._refreshTemplates()
    if (root.window?.visible) {
      root._shownBefore = true
      Qt.callLater(root._focusView)
    }
    Qt.callLater(function() { root.tabsShown = true })
  }

  property Connections pickerConnection: Connections {
    target: root.controller.app
    function onRequestSerialChanged() { root.adoptRequest() }
  }

  property Connections prefsConnection: Connections {
    target: root.controller.app
    function onPrefsChanged() {
      if (!deviceHideTimer.running && !deviceRevealTimer.running)
        root.showHiddenDevices = root.prefs.showHiddenDevices === true
      if (root._handleTreePrefChange()) {
        if (root.rows.length > 0) root._syncRows()
        if (root.splitRows.length > 0) root._syncSplitRows()
      }
      Qt.callLater(root._refreshSplitOrder)
      Qt.callLater(root._refreshGroupProjection)
      if (root.splitOpen && root.splitDir === "" && root.dir !== "" && !root.trashOpen)
        Qt.callLater(function() { root._loadSplitDir(root.dir) })
    }
  }

  Component.onDestruction: {
    // The shared splitOpen preference is only the template a fresh window
    // seeds from; the last window to die leaves its own state there, which
    // is what the single-window build always persisted.
    root.controller?.app?.setPref("splitOpen", root.splitOpen)
    if (root._externalDragActive)
      FileDragPreview.end(root._windowKey)
    FileManagerBackend.release(root)
  }

  // Mutation boundaries translate a selected identity into the backend's
  // lossless form. A display path without a known row stays a string and the
  // backend's unique-match check applies; a row with a pathKey is sent as
  // {path, pathKey} (arrays) or with a sibling *Key field (scalars), so a
  // colliding display name can never choose the wrong inode.
  function _keyedArg(value) {
    if (value === null || value === undefined) return value
    if (typeof value === "object") return value
    const text = String(value)
    const path = root._knownPaths[text]
    if (path !== undefined)
      return text === path ? text : { path: path, pathKey: text }
    const pathKey = root._knownPathKeys[text]
    if (pathKey !== undefined)
      return String(pathKey) === text ? text : { path: text, pathKey: String(pathKey) }
    return value
  }
  function _prepareArgs(args) {
    if (!args || typeof args !== "object") return args
    const out = Object.assign({}, args)
    // One backend serves every window, and replaceKeys are global there:
    // an unnamespaced "directory" key would let one window's navigation
    // supersede another's (and watch slots would overwrite each other).
    // Every request this window makes funnels through here, so namespacing
    // at this one edge keeps the rule total.
    if (typeof out.replaceKey === "string" && out.replaceKey !== "")
      out.replaceKey = root._windowKey + ":" + out.replaceKey
    if (typeof out.watchSlot === "string" && out.watchSlot !== "")
      out.watchSlot = root._windowKey + "-" + out.watchSlot
    const scalarKeys = { path: "pathKey", root: "rootKey", destination: "destinationKey" }
    for (const field in scalarKeys) {
      if (typeof out[field] !== "string" || out[scalarKeys[field]] !== undefined) continue
      const arg = root._keyedArg(out[field])
      if (typeof arg !== "object") continue
      out[field] = arg.path
      out[scalarKeys[field]] = arg.pathKey
    }
    const arrays = ["paths", "sources", "targets"]
    for (let a = 0; a < arrays.length; a++) {
      const field = arrays[a]
      if (!Array.isArray(out[field])) continue
      out[field] = out[field].map(value => root._keyedArg(value))
    }
    return out
  }

  function _request(command, args, onOk, onFail, onEvent) {
    return FileManagerBackend.request(command, root._prepareArgs(args), onOk, onFail, onEvent, root)
  }

  function _mutate(command, args, onOk, onFail, notice) {
    args = root._prepareArgs(args)
    // The Places trash row follows the Trash's contents. No directory load
    // changes those, so a mutation reply is the one place to refresh it.
    const archiveTrash = (command === "archiveExtract" && args?.trashSource === true)
      || command === "archiveResolve"
    const touchesTrash = command === "trash" || command === "restoreTrash"
      || command === "emptyTrash" || archiveTrash || (command === "delete" && root.trashOpen)
    const done = touchesTrash && typeof onOk === "function"
      ? result => { onOk(result); root._loadPlaces() }
      : onOk
    return FileManagerBackend.mutate(command, args, done, onFail, notice, null,
      root._windowKey)
  }

  property Connections backendConnection: Connections {
    target: FileManagerBackend
    function onEvent(payload) {
      if (payload.event === "changed") {
        root._directoryChanged(payload, false)
        root._directoryChanged(payload, true)
        root._refreshPropertiesFromEvent(payload.path)
      } else if (payload.event === "devicesChanged") {
        devicesRefreshTimer.restart()
        root._loadNetworks()
      } else if (payload.event === "templatesChanged") {
        root._refreshTemplates()
      }
    }
    function onReadyChanged() {
      root._refreshPreview()
      if (root.ready) root._refreshTemplates()
    }
    function onStagedOutputsPublished(outputs) { root._queueOutputFades(outputs) }
    function onBusyChanged() { root._syncClosePrompt() }
    function onCanCancelChanged() { root._syncClosePrompt() }
    function onOperationCountChanged() { root._syncClosePrompt() }
    function onArchiveConflictRequested() {
      if (root.window?.visible && !root.modalActive && root.renamingPath === "" && !root.pathEditing
          && FileManagerBackend.archiveTaskFor(root._windowKey)?.conflict)
        root._openArchiveConflict()
    }
    function onArchivePasswordRequested() {
      if (root.window?.visible && !root.modalActive && root.renamingPath === "" && !root.pathEditing
          && FileManagerBackend.archiveTaskFor(root._windowKey)?.retry)
        root._openArchiveRetry()
    }
  }

  function _refreshTreeWatcherPath(path, split) {
    const targetSplit = split === true
    const cache = root._treeCacheFor(targetSplit)
    const oldRows = cache[path]
    if (!Array.isArray(oldRows)) return
    let depth = Number(oldRows[0]?.depth ?? NaN)
    if (!Number.isFinite(depth)) {
      const display = targetSplit ? root._splitViewModelRows : root._viewModelRows
      depth = 1
      for (let i = 0; i < display.length; i++) {
        if (String(display[i]?.path ?? "") === path) {
          depth = root._treeRowDepth(display[i], targetSplit) + 1
          break
        }
      }
    }
    const nextCache = Object.assign({}, cache)
    delete nextCache[path]
    root._treeSetCache(targetSplit, nextCache)
    root._treeLoad(path, targetSplit, depth, false)
  }

  function _applyTreeWatcherUpdate(payload, split) {
    const targetSplit = split === true
    const path = String(payload.path ?? "")
    const cache = root._treeCacheFor(targetSplit)
    const oldRows = cache[path]
    if (!Array.isArray(oldRows)) return
    if (!Array.isArray(payload.entries)) {
      root._refreshTreeWatcherPath(path, targetSplit)
      return
    }
    const order = root._listingOrder(targetSplit)
    const compare = FilePickerModel.rowComparator(order.key, order.descending, order.options)
    const showHidden = targetSplit ? root.splitShowHidden : root.prefs.showHidden === true
    const updates = new Map()
    const entries = Array.isArray(payload.entries) ? payload.entries : []
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i]
      if (!entry) continue
      if (entry.hidden === true && !showHidden) continue
      updates.set(root._rowIdentity(entry), entry)
    }
    const removed = new Set(Array.isArray(payload.removed) ? payload.removed : [])
    const patched = root._patchDirectoryRows(oldRows, updates, removed, order, compare)
    if (patched === oldRows) return
    let depth = Number(oldRows[0]?.depth ?? NaN)
    if (!Number.isFinite(depth)) {
      const display = targetSplit ? root._splitViewModelRows : root._viewModelRows
      depth = 1
      for (let i = 0; i < display.length; i++) {
        if (String(display[i]?.path ?? "") === path) {
          depth = root._treeRowDepth(display[i], targetSplit) + 1
          break
        }
      }
    }
    const kept = []
    for (let i = 0; i < patched.length; i++) {
      const row = patched[i]
      if (!row) continue
      const next = Object.assign({}, row)
      next.depth = depth
      kept.push(next)
    }
    root._rememberRows(kept)
    const nextCache = Object.assign({}, cache)
    nextCache[path] = kept
    root._treeSetCache(targetSplit, nextCache)
    const page = root._treePagesFor(targetSplit)[path]
    const nextTruncated = Object.assign({}, root._treeTruncatedFor(targetSplit))
    if (page?.hasMore === true) nextTruncated[path] = true
    else delete nextTruncated[path]
    root._treeSetTruncated(targetSplit, nextTruncated)
    if (root._treeIsExpanded(path, targetSplit)) {
      const keepY = root._treeViewFor(targetSplit)?.contentY ?? 0
      root._syncTreeRows(targetSplit, keepY)
      root._pruneSelectionFor(targetSplit)
    }
    if (targetSplit ? root.splitDirInGitRepo : root.dirInGitRepo)
      root._requestGitSigns(path, targetSplit, true)
  }

  function _directoryChanged(payload, split) {
    if (split) {
      if (!root.splitOpen) return
      if (root.splitTreeActive && root._splitTreeCache[payload.path] !== undefined) {
        root._applyTreeWatcherUpdate(payload, true)
        return
      }
      if (payload.path !== root.splitDir) return
    } else {
      if (root.trashOpen) return
      if (root.treeActive && root._treeCache[payload.path] !== undefined) {
        root._applyTreeWatcherUpdate(payload, false)
        return
      }
      if (payload.path !== root.dir) return
    }
    const page = split ? root._splitPage : root._page
    // A continuation snapshot cannot be patched through a partial listing.
    // Wait for a replacement if the current read still owns the listing.
    if (!Array.isArray(payload.entries) || page.cursor !== ""
        || (split ? root.splitLoading : root.loading)) {
      const timer = split ? splitReloadTimer : reloadTimer
      const generation = split ? root._splitGen : root._loadGen
      if (timer.running && timer.generation === generation) return
      timer.generation = generation
      timer.restart()
      return
    }

    const order = root._listingOrder(split)
    const updates = new Map(payload.entries.map(entry => [root._rowIdentity(entry), entry]))
    const removed = new Set(payload.removed ?? [])
    const compare = FilePickerModel.rowComparator(order.key, order.descending, order.options)
    const base = split ? root.splitBaseEntries : root.baseEntries
    const patched = root._patchDirectoryRows(base, updates, removed, order, compare)
    const search = split ? root.splitSearchOpen : root.searchOpen
    const mode = split ? root.splitQueryMode : root.queryMode
    let rowsChanged = patched !== base
    if (split) {
      root.splitBaseEntries = patched
      if (search && mode === "search") {
        const matches = root._replaceRowFacts(root.splitSearchEntries, updates, removed)
        rowsChanged = matches !== root.splitSearchEntries
        if (rowsChanged) {
          root.splitSearchEntries = matches
          root._rebuildSplit()
        }
      } else if (patched !== base) root._rebuildSplit(order)
      if (rowsChanged) root._pruneSplitSelection()
      if (typeof payload.freeBytes === "number") root.splitFreeBytes = payload.freeBytes
    } else {
      root.baseEntries = patched
      if (search && mode === "search") {
        const matches = root._replaceRowFacts(root.searchEntries, updates, removed)
        rowsChanged = matches !== root.searchEntries
        if (rowsChanged) {
          root.searchEntries = matches
          root._rebuild()
        }
      } else if (patched !== base) root._rebuild(order)
      if (rowsChanged) root._pruneSelection()
      if (typeof payload.freeBytes === "number") root.freeBytes = payload.freeBytes
    }
    if (split ? root.splitDirInGitRepo : root.dirInGitRepo)
      root._requestGitSigns(payload.path, split, false)
  }

  function _patchDirectoryRows(rows, updates, removed, order, compare) {
    const kept = []
    const pending = new Map(updates)
    let sorted = true
    for (const row of rows) {
      const key = root._rowIdentity(row)
      if (removed.has(key)) continue
      const update = updates.get(key)
      if (update !== undefined) {
        if (compare(row, update) !== 0) continue
        pending.delete(key)
      }
      const next = update ?? row
      if (sorted && kept.length > 0 && compare(kept[kept.length - 1], next) > 0) sorted = false
      kept.push(next)
    }
    if (kept.length === rows.length && updates.size === 0) return rows
    const existing = sorted ? kept : FilePickerModel.sortRows(kept, order.key, order.descending, order.options)
    return FilePickerModel.mergeRows(existing, Array.from(pending.values()),
      order.key, order.descending, order.options)
  }

  function _replaceRowFacts(rows, updates, removed) {
    let replaced = null
    for (let i = 0; i < rows.length; i++) {
      const key = root._rowIdentity(rows[i])
      const update = updates.get(key)
      if (removed?.has(key)) {
        if (replaced === null) replaced = rows.slice(0, i)
        continue
      }
      if (update !== undefined) {
        if (replaced === null) replaced = rows.slice(0, i)
      }
      if (replaced !== null) replaced.push(update ?? rows[i])
    }
    return replaced ?? rows
  }

  // Search rows mirror the walked subtree, so a mutation must patch the
  // result list before the next directory reply arrives: the watcher only
  // covers the folder being listed, not every subfolder in the walk.
  function _searchRelativePath(path, rootDir) {
    const full = String(path ?? "")
    let base = String(rootDir ?? "")
    if (base.length > 1 && base.endsWith("/")) base = base.slice(0, -1)
    if (base === "/" && full.startsWith("/")) return full.substring(1)
    if (base !== "" && full.startsWith(base + "/"))
      return full.substring(base.length + 1)
    return full
  }

  function _searchRowMatches(row, query, rootDir) {
    const needle = String(query ?? "").trim()
    if (needle === "") return false
    const relative = root._searchRelativePath(row?.path ?? "", rootDir)
    return relative.toLowerCase().indexOf(needle.toLowerCase()) >= 0
  }

  // A removed folder takes every search hit beneath it with it, even when
  // only the folder row was selected. Filter results come from baseEntries,
  // so drop those too for an immediate patch until the reload lands.
  function _dropSearchRows(values) {
    if (!Array.isArray(values) || values.length === 0) return
    const removed = new Set()
    const prefixes = []
    for (let i = 0; i < values.length; i++) {
      const text = String(values[i] ?? "")
      if (text === "") continue
      removed.add(text)
      const mapped = String(root._knownPaths[text] ?? "")
      const path = mapped !== "" ? mapped : (text.charAt(0) === "/" ? text : "")
      if (path !== "") prefixes.push(path.endsWith("/") ? path : path + "/")
    }
    if (removed.size === 0) return
    const drop = rows => {
      let out = null
      for (let i = 0; i < rows.length; i++) {
        const row = rows[i]
        const identity = String(root._rowIdentity(row))
        const path = String(row?.path ?? "")
        let gone = removed.has(identity) || removed.has(path)
        if (!gone) {
          for (let p = 0; p < prefixes.length; p++) {
            if (path.startsWith(prefixes[p])) { gone = true; break }
          }
        }
        if (gone) {
          if (out === null) out = rows.slice(0, i)
          continue
        }
        if (out !== null) out.push(row)
      }
      return out
    }
    const main = drop(root.searchEntries)
    if (main !== null) {
      root.searchEntries = main
      root._rebuild()
      root._pruneSelection()
    }
    const split = drop(root.splitSearchEntries)
    if (split !== null) {
      root.splitSearchEntries = split
      root._rebuildSplit()
      root._pruneSplitSelection()
    }
    if (root.searchOpen && root.queryMode === "filter") {
      const next = drop(root.baseEntries)
      if (next !== null) {
        root.baseEntries = next
        root._rebuild()
        root._pruneSelection()
      }
    }
    if (root.splitSearchOpen && root.splitQueryMode === "filter") {
      const next = drop(root.splitBaseEntries)
      if (next !== null) {
        root.splitBaseEntries = next
        root._rebuildSplit()
        root._pruneSplitSelection()
      }
    }
  }

  function _updateSearchRename(oldKey, entry) {
    if (!entry || !root.searchOpen || root.queryMode !== "search") return
    const rows = root.searchEntries
    let oldRow = null
    for (let i = 0; i < rows.length; i++) {
      if (root._rowIdentity(rows[i]) === oldKey) { oldRow = rows[i]; break }
    }
    // Renaming a folder changes every descendant path and path key; a fresh
    // walk is the only exact way to rebuild matches below the new name.
    if (oldRow !== null && oldRow.isDir === true) {
      root._runSearch("main")
      return
    }
    const keep = root._searchRowMatches(entry, root.searchQuery, root.dir)
    let changed = false
    const next = []
    for (let i = 0; i < rows.length; i++) {
      if (root._rowIdentity(rows[i]) === oldKey) {
        changed = true
        if (keep) next.push(entry)
        continue
      }
      next.push(rows[i])
    }
    if (!changed) return
    root.searchEntries = next
    root._rebuild()
  }

  onModalActiveChanged: if (root.modalActive) root._hoverPathIndex = -1

  function _formatExactBytes(bytes) {
    const n = Math.max(0, Math.round(Number(bytes) || 0))
    const exact = String(n).replace(/\B(?=(\d{3})+(?!\d))/g, ",")
    return FilePickerModel.formatSize(n) + " (" + exact + " bytes)"
  }

  function _refreshSelectionInfo() {
    root._selectionInfoGen++
    root._selectionChildCount = -1
    root._selectionInfoPath = root._selectedFolderPath
    root._selectionInfoKey = String(root.focusSelectedRow?.pathKey ?? "")
    if (root._selectionInfoPath === "") {
      selectionInfoTimer.stop()
      return
    }
    selectionInfoTimer.restart()
  }

  readonly property var selectedStatusParts: {
    const selected = root.focusSelectedRows
    const parts = []
    if (selected.length === 0) return parts
    if (selected.length === 1) {
      const row = selected[0]
      const showTarget = root.prefs.preview !== true && row.isSymlink === true
      const target = showTarget ? String(row.target ?? "").trim() : ""
      const broken = showTarget && row.broken === true
      parts.push({ text: String(row.name ?? "") })
      // With no preview pane there is nowhere else to show where a link
      // points, so the filename module carries it as an italic suffix. Only
      // the target turns muted red; the name and icon stay normal.
      if (target !== "")
        parts.push({ text: "-> " + target, italic: true, target: true,
          broken: broken })
      if (row.isDir === true) {
        if (root._selectionInfoPath === String(row.path ?? "")
            && (root._selectionInfoKey === ""
              || root._selectionInfoKey === String(row.pathKey ?? ""))
            && root._selectionChildCount > 0)
          parts.push({ text: root._selectionChildCount + (root._selectionChildCount === 1
            ? " item" : " items") })
      } else if ((Number(row.size) || 0) > 0) {
        parts.push({ text: root._formatExactBytes(row.size) })
      }
      return parts
    }
    let folders = 0
    let files = 0
    let bytes = 0
    for (let i = 0; i < selected.length; i++) {
      if (selected[i].isDir === true) folders++
      else {
        files++
        bytes += Number(selected[i].size) || 0
      }
    }
    parts.push({ text: selected.length + " selected" })
    if (folders > 0)
      parts.push({ text: folders + (folders === 1 ? " folder" : " folders") })
    if (files > 0)
      parts.push({ text: files + (files === 1 ? " file" : " files") })
    if (bytes > 0) parts.push({ text: root._formatExactBytes(bytes) })
    return parts
  }
  readonly property string selectedStatusText: root.selectedStatusParts
    .map(part => part.text).join("  •  ")

  // ------------------------------------------------------------- presentation

  // GIO addresses network locations with a URI. They stay URIs in the path
  // bar, tabs, history and backend requests; only file:// is reduced to the
  // local path it names.
  function _isRemoteUri(value) {
    return Listing.isRemoteUri(value)
  }

  function _networkSchemes() {
    // The installed GVfs build is the authority on what can actually mount.
    // The protocol table is the fallback for the frame before the backend
    // answers, and is also what the address examples rotate through.
    return Array.isArray(root.networkSchemes) && root.networkSchemes.length > 0
      ? root.networkSchemes : NetworkProtocols.schemes()
  }

  function _networkSchemeSupported(scheme) {
    return root._networkSchemes().indexOf(String(scheme ?? "").toLowerCase()) >= 0
  }

  function _networkSchemePrefix(scheme) {
    const target = String(scheme ?? "").toLowerCase()
    return root._networkSchemes().some(item =>
      String(item).toLowerCase().indexOf(target) === 0)
  }

  // Live feedback for the address field. A suffix of a supported scheme
  // ("sftp", "sftp:", "sftp:/") is still in progress, but a scheme that has
  // already diverged from every supported protocol is red immediately, so
  // "sftpppp" does not sit there looking valid. Unknown protocols are also
  // rejected, so http:// does not look like a network address just because
  // it parses as a URI.
  function _networkAddressInvalid(value) {
    const text = String(value ?? "").trim()
    if (text === "") return false
    const schemeMatch = text.match(/^([A-Za-z][A-Za-z0-9+.-]*)([:/]|$)/)
    if (!schemeMatch) return true
    const scheme = schemeMatch[1].toLowerCase()
    if (text.indexOf("://") < 0) {
      if (!root._networkSchemePrefix(scheme)) return true
      return !/^[A-Za-z][A-Za-z0-9+.-]*:?\/?$/.test(text)
    }
    if (!root._networkSchemeSupported(scheme)) return true
    if (/\s/.test(text)) return true
    const rest = text.slice(text.indexOf("://") + 3)
    if (rest === "") return true
    const authority = rest.split(/[/?#]/)[0]
    if (authority === "") return true
    const host = authority.slice(authority.lastIndexOf("@") + 1)
    if (host === "") return true
    if (host.charAt(0) === "[" && host.charAt(host.length - 1) !== "]")
      return true
    return false
  }


  function _parentLocation(path) {
    return Listing.parentLocation(path)
  }

  // The sidebar row that owns a location: the longest matching mount root, so
  // a phone is still recognised inside its storage tree.
  function _deviceRowForLocation(location) {
    const key = root._networkUriKey(location)
    if (key === "") return null
    // The path glyph and the section row must share the same identity, so this
    // lookup reads the unfiltered list: a portable row moved to REMOVABLE
    // DISKS still names the path field's smartphone/camera glyph.
    const rows = root.allNetworkRows
    let best = null
    let bestLength = -1
    for (let i = 0; i < rows.length; i++) {
      const rowKey = root._networkUriKey(rows[i].uri)
      if (rowKey === "") continue
      if (key !== rowKey && !key.startsWith(rowKey + "/")) continue
      if (rowKey.length > bestLength) {
        best = rows[i]
        bestLength = rowKey.length
      }
    }
    return best
  }

  function _deviceLabelForLocation(location) {
    return String(root._deviceRowForLocation(location)?.label ?? "").trim()
  }

  // The sidebar's glyph is a presentation of the same row data the path bar
  // reads. A phone/tablet is identified by the backend's classification, not
  // by its display name; cameras keep their own glyph and every other network
  // location keeps the link glyph the section has always used.
  function _networkRowIcon(row) {
    if (row?.smartphone === true) return "smartphone"
    if (String(row?.icon ?? "") === "camera") return "camera"
    return "link"
  }

  function _remotePathIcon(path) {
    if (!root._isRemoteUri(path)) return "file-network"
    const row = root._deviceRowForLocation(path)
    const icon = String(row?.icon ?? "")
    return icon !== "" ? icon : "file-network"
  }

  function _locationName(path) {
    const text = String(path ?? "")
    if (!root._isRemoteUri(text)) return FilePickerModel.basename(text)
    const clean = text.replace(/\/+$/, "")
    const authorityEnd = clean.indexOf("/", clean.indexOf("://") + 3)
    if (authorityEnd < 0) {
      // A device root is named by its row (the phone's own name), never by
      // the mtp:// address it is addressed with.
      const device = root._deviceLabelForLocation(clean)
      return device !== "" ? device
        : clean.replace(/^[A-Za-z][A-Za-z0-9+.-]*:\/\//, "")
    }
    return Listing.decodeUriPart(clean.slice(clean.lastIndexOf("/") + 1))
  }


  function _buildCrumbs(path, rootBrowse, rootPath) {
    const origin = Listing.remoteOrigin(path)
    const label = origin === "" ? "" : root._deviceLabelForLocation(origin)
    return Listing.buildCrumbs(path, rootBrowse, rootPath ?? root._rootBrowsePath, Paths.home, label)
  }

  function _scrollCrumbs() {
    // The Flickable lives inside `content`; root-level JS cannot resolve its
    // id, so the short handler is a function on that Item instead.
    content.scrollCrumbs()
  }

  function _gitSignColors(value, stagedValue, unstagedValue) {
    if (!root.gitSignsEnabled) return []
    const entries = GitSigns.sideColors(value, stagedValue, unstagedValue)
    const out = []
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i]
      out.push(Ui.tint(entry.colorKey,
        entry.alpha * GitSigns.colorAlpha(entry.colorKey)))
    }
    return out
  }

  function _applyGitSignsToRows(rows, entries) {
    if (!Array.isArray(rows)) return rows
    let changed = false
    const out = new Array(rows.length)
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]
      if (!row) { out[i] = row; continue }
      const key = String(row.pathKey || row.key || "")
      const info = key !== "" && entries && typeof entries === "object"
        ? entries[key] ?? null : null
      const status = Number(info?.gitStatus ?? 0)
      const staged = Number(info?.gitStaged ?? 0)
      const unstaged = Number(info?.gitUnstaged ?? 0)
      const counts = String(info?.gitCounts ?? "")
      const stagedCounts = String(info?.gitStagedCounts ?? "")
      const unstagedCounts = String(info?.gitUnstagedCounts ?? "")
      if (Number(row.gitStatus ?? 0) === status
          && Number(row.gitStaged ?? 0) === staged
          && Number(row.gitUnstaged ?? 0) === unstaged
          && String(row.gitCounts ?? "") === counts
          && String(row.gitStagedCounts ?? "") === stagedCounts
          && String(row.gitUnstagedCounts ?? "") === unstagedCounts) {
        out[i] = row
        continue
      }
      changed = true
      out[i] = Object.assign({}, row, {
        gitStatus: status,
        gitStaged: staged,
        gitUnstaged: unstaged,
        gitCounts: counts,
        gitStagedCounts: stagedCounts,
        gitUnstagedCounts: unstagedCounts
      })
    }
    return changed ? out : rows
  }

  function _requestGitSigns(path, split, tree, onResult, onError) {
    const clean = String(path ?? "")
    if (clean === "") return
    const targetSplit = split === true
    const pane = targetSplit ? "split" : "main"
    const replaceKey = "gitSigns:" + pane
      + (tree === true ? ":tree:" + clean : "")
    root._request("gitSigns", { root: clean, replaceKey: replaceKey }, result => {
      if (typeof onResult === "function") onResult(result)
      const entries = result?.entries && typeof result.entries === "object"
        ? result.entries : ({})
      if (tree === true) {
        const cache = root._treeCacheFor(targetSplit)
        const oldRows = cache[clean]
        if (!Array.isArray(oldRows)) return
        let patched = root._applyGitSignsToRows(oldRows, entries)
        if (patched === oldRows) return
        const order = root._listingOrder(targetSplit)
        patched = FilePickerModel.sortRows(patched,
          order.key, order.descending, order.options)
        root._rememberRows(patched)
        const nextCache = Object.assign({}, cache)
        nextCache[clean] = patched
        root._treeSetCache(targetSplit, nextCache)
        if (root._treeIsExpanded(clean, targetSplit)) {
          const keepY = root._treeViewFor(targetSplit)?.contentY ?? 0
          root._syncTreeRows(targetSplit, keepY)
        }
        return
      }
      if (targetSplit) {
        if (!root.splitOpen || root.splitDir !== clean) return
        let patchedBase = root._applyGitSignsToRows(root.splitBaseEntries, entries)
        let changed = patchedBase !== root.splitBaseEntries
        if (changed) root.splitBaseEntries = patchedBase
        if (root.splitSearchOpen && root.splitQueryMode === "search") {
          const patchedSearch = root._applyGitSignsToRows(root.splitSearchEntries, entries)
          if (patchedSearch !== root.splitSearchEntries) {
            root.splitSearchEntries = patchedSearch
            changed = true
          }
        }
        if (changed) root._rebuildSplit()
        return
      }
      if (root.trashOpen || root.dir !== clean) return
      let patchedBase = root._applyGitSignsToRows(root.baseEntries, entries)
      let changed = patchedBase !== root.baseEntries
      if (changed) root.baseEntries = patchedBase
      if (root.searchOpen && root.queryMode === "search") {
        const patchedSearch = root._applyGitSignsToRows(root.searchEntries, entries)
        if (patchedSearch !== root.searchEntries) {
          root.searchEntries = patchedSearch
          changed = true
        }
      }
      if (changed) root._rebuild()
    }, error => {
      if (typeof onError === "function") onError(error)
    })
  }

  function _iconOf(row) {
    if (row.isDir) return row.isGitRepo === true ? "file-folder-git" : "file-folder"
    if (row.kind === "script") return "file-code"
    const icon = FileIcons.extIconName(row.name)
    if (icon !== "") return icon
    if (row.kind === "binary") return "file-binary"
    if (row.kind === "text") return "file-code"
    if (row.kind === "pdf") return "file-pdf"
    if (row.kind === "archive") return "file-archive"
    if (row.kind === "image") return "file-image"
    if (row.kind === "video") return "file-video"
    if (row.kind === "audio") return "file-music"
    if (row.kind === "font") return "file-font"
    return "file"
  }

  // The icon glyph, not its tile, carries the entry's kind colour: device
  // nodes yellow, executable programs and scripts green.
  function _iconColorKey(row) {
    if (row === null || row === undefined) return "foreground_1"
    if (row.isDir) return "accent"
    if (row.kind === "device" || String(row.path ?? "").startsWith("/dev/"))
      return "yellow"
    // A link shows the target's icon, but its colour stays neutral: the
    // executable bit belongs to the target, not to the symlink itself.
    if (row.isSymlink === true && row.isDir !== true) return "foreground_1"
    if (row.executable === true) return "green"
    return "foreground_1"
  }

  function _inViewport(item, view) {
    if (!item || !view) return false
    // Read the scroll offsets so the binding re-evaluates as the view scrolls;
    // mapToItem then handles nested grouped-grid delegate coordinates.
    const scroll = Number(view.contentX) + Number(view.contentY)
    const p = item.mapToItem(view, 0, 0)
    return scroll > -1e12 && p.x + item.width > 0 && p.x < view.width
      && p.y + item.height > 0 && p.y < view.height
  }

  // A view's content origin moves when entries outside the viewport are
  // inserted or removed: delegates keep their absolute positions and the view
  // shifts originY instead of laying every item out again. The scrollable
  // band is therefore [originY, originY + contentHeight - height], not
  // [0, contentHeight - height]. Treating the latter as absolute moved the
  // visible window above the item band after a mutation and painted nothing.
  function _viewMinScroll(view) {
    return view ? view.originY : 0
  }

  function _viewMaxScroll(view) {
    return view ? view.originY + Math.max(0, view.contentHeight - view.height) : 0
  }

  // The Trash column names the folder an item came from, not the item: the
  // row already carries its own name, so repeating it only steals space from
  // the column. `originalPath` stays complete on the row for restore and
  // every other action; only the painted label is shortened.
  function _originalFolderLabel(row) {
    const path = String(row?.originalPath ?? "")
    if (path === "") return ""
    const label = root._homeLabel(FilePickerModel.parentPath(path))
    if (label === "" || label.endsWith("/")) return label
    return label + "/"
  }

  // The Trash column abbreviates the user's own home so the location reads as
  // a place instead of a wall of path. Only the painted label changes; the
  // row keeps the real originalPath for restore and every other action.
  function _homeLabel(path) {
    const text = String(path ?? "")
    const home = String(Paths.home ?? "")
    if (home === "" || text === "") return text
    if (text === home) return "~/"
    if (text.startsWith(home + "/")) return "~/" + text.slice(home.length + 1)
    return text
  }

  function _detailColumnText(row, key) {
    if (!row) return ""
    switch (key) {
    case "size":
      if (row.isDir === true) return ""
      // A zero-byte file has a known size. formatSize treats zero as "no
      // copy", which in this table would read as an unavailable fact.
      return row.size !== undefined && row.size !== null && Number(row.size) === 0
        ? "0 B" : FilePickerModel.formatSize(row.size)
    case "type": return root.trashOpen
      ? root._originalFolderLabel(row) : String(row.typeLabel ?? "")
    case "path": return row.isSymlink === true ? String(row.target ?? "") : ""
    case "modified": return root._modifiedLabel(row.modified)
    case "git": return GitSigns.sideSummary(row.gitStaged ?? 0, row.gitUnstaged ?? 0,
      row.gitStagedCounts ?? "", row.gitUnstagedCounts ?? "",
      row.gitStatus ?? 0, row.gitCounts ?? "")
    case "permissions": return String(row.permissions ?? "")
    case "octal": return String(row.octal ?? "")
    case "owner": return String(row.owner ?? "")
    case "group": return String(row.group ?? "")
    case "created": return root._modifiedLabel(row.created)
    }
    return ""
  }

  // A dash marks a fact the app could not obtain: an unreadable remote entry,
  // a filesystem without a birth time. A value the row's kind simply does not
  // have, like a folder's size or a regular file's link target, stays blank.
  function _detailColumnApplicable(row, key) {
    if (!row) return false
    switch (key) {
    case "size": return row.isDir !== true
    case "path": return row.isSymlink === true
    case "git": return false
    }
    return true
  }

  function _detailColumnDisplay(row, key) {
    const text = root._detailColumnText(row, key)
    if (text !== "") return text
    return root._detailColumnApplicable(row, key) ? "-" : ""
  }

  // The Modified column always names the day as well as the clock, including
  // for an entry changed today. `now` is pinned to the epoch so the shared
  // formatter takes its "other day" branch and the date/time format stays the
  // one it already uses; sorting reads the numeric timestamp, not this text.
  function _modifiedLabel(ms) {
    return Number(ms) > 0 ? ClockFmt.formatTime(Number(ms), 0, root.use12h) : ""
  }

  function _sortOptions() {
    return {
      foldersFirst: root.prefs.foldersFirst !== false,
      hiddenLast: root.prefs.hiddenLast === true
    }
  }

  function _viewLabel(view) {
    return view === "icons" ? "Icons" : view === "list" ? "List" : "Details"
  }

  function _viewIcon(view) {
    return view === "icons" ? "grid" : view === "list" ? "rows-3" : "list"
  }

  function _viewVisible(mode, pane) {
    return (pane === "split" ? root.splitViewMode : root.mainViewMode) === mode
  }

  function _paneGroupKey(split) {
    return split ? root.splitGroupKey : root.mainGroupKey
  }

  function _paneGrouping(split) {
    return root._paneGroupKey(split) !== "none"
  }

  function _paneGroupedGrid(split) {
    return root._paneGrouping(split)
      && (split ? root.splitViewMode : root.mainViewMode) !== "details"
  }

  function _viewForMode(mode, split) {
    const grouped = root._paneGrouping(split) && mode !== "details"
    if (split) {
      if (mode === "details") return splitList
      if (mode === "list") return grouped ? (root.splitGroupedCompactListViewRef ?? splitGroupedCompactList)
        : splitCompactList
      return grouped ? (root.splitGroupedGridViewRef ?? splitGroupedGrid) : splitGrid
    }
    if (mode === "details") return root.listViewRef ?? listView
    if (mode === "list") return grouped ? (root.groupedCompactListViewRef ?? groupedCompactList)
      : (root.compactListViewRef ?? compactList)
    return grouped ? (root.groupedGridViewRef ?? groupedGrid)
      : (root.gridViewRef ?? gridView)
  }

  function _activeIconsView(split) {
    return root._viewForMode("icons", split)
  }

  function _activeListView(split) {
    return root._viewForMode("list", split)
  }

  function _groupOptions(split) {
    return {
      descending: split ? root.splitSortDescending : root.prefs.sortDescending === true,
      sortKey: split ? root.splitSortKey : root.prefs.sortKey
    }
  }

  function _sectionLabelMap(rows, labels) {
    const map = {}
    if (!Array.isArray(rows) || !Array.isArray(labels)) return map
    for (let i = 0; i < rows.length; i++)
      map[root._rowIdentity(rows[i])] = String(labels[i] ?? "")
    return map
  }

  function _viewOpacity(mode, pane) {
    return 1
  }

  // ------------------------------------------------------------- tree mode
  function _treeEligible(split) {
    if (split === true) {
      if (!root.splitDetailsActive) return false
      if (root.splitSearchOpen && root.splitQueryMode === "search") return false
      return true
    }
    if (!root.detailsActive) return false
    if (root.trashOpen) return false
    if (root.searchOpen && root.queryMode === "search") return false
    return true
  }

  // Read the preference directly: signal handlers on `prefs` can run before
  // the derived treeActive binding has caught up.
  function _treeModeOn(split) {
    return root.prefs.tree === true && root._treeEligible(split)
  }

  function _treeExpandedFor(split) {
    return split ? root._splitTreeExpanded : root._treeExpanded
  }
  function _treeCacheFor(split) {
    return split ? root._splitTreeCache : root._treeCache
  }
  function _treeTruncatedFor(split) {
    return split ? root._splitTreeTruncated : root._treeTruncated
  }
  function _treePagesFor(split) {
    return split ? root._splitTreePages : root._treePages
  }
  function _treeSetPages(split, value) {
    if (split) root._splitTreePages = value
    else root._treePages = value
  }
  function _treeLoadingFor(split) {
    return split ? root._splitTreeLoading : root._treeLoading
  }
  function _treeViewFor(split) {
    return split ? splitList : listView
  }
  function _treeIsExpanded(path, split) {
    return root._treeExpandedFor(split)[String(path ?? "")] === true
  }
  function _treeRowDepth(row, split) {
    return Math.max(0, Number(row?.depth ?? 0) || 0)
  }
  function _treeRowExpanded(row, split) {
    if (!row || row.isDir !== true) return false
    const modeClosing = split === true
      ? root._splitTreeModeClosing : root._treeModeClosing
    if (modeClosing) return false
    const path = String(row.path ?? "")
    if (root._treeClosingPathMatches(path, split)) return false
    return root._treeExpandedFor(split)[path] === true
  }
  function _treePathDescends(path, base) {
    const text = String(path ?? "")
    const parent = String(base ?? "")
    if (parent === "" || text === parent) return false
    if (parent === "/") return text.startsWith("/")
    return text.startsWith(parent + "/")
  }
  function _treeClosingPathMatches(path, split) {
    const closing = split ? root._splitTreeClosingPath : root._treeClosingPath
    if (closing === "") return false
    return String(path ?? "") === closing
      || root._treePathDescends(path, closing)
  }
  function _treeRowClosing(row, split) {
    if (!row) return false
    if (split === true ? root._splitTreeModeClosing : root._treeModeClosing)
      return root._treeRowDepth(row, split) > 0
    const closing = split ? root._splitTreeClosingPath : root._treeClosingPath
    return closing !== "" && root._treePathDescends(row.path, closing)
  }
  function _treeRowOpening(row, split) {
    if (!row) return false
    if (split === true ? root._splitTreeModeClosing : root._treeModeClosing)
      return false
    const opening = split ? root._splitTreeOpeningPath : root._treeOpeningPath
    const active = split ? root._splitTreeOpening : root._treeOpening
    if (!active || opening === "") return false
    return root._treePathDescends(row.path, opening)
  }
  function _treeRowOpenFade(split) {
    return split ? root._splitTreeOpenFade : root._treeOpenFade
  }
  function _treeRowChevronWidth(split) {
    return split ? root.splitTreeChevronWidth : root.treeChevronWidth
  }
  function _treeChevronSlotWidth(split) {
    return split ? root.splitTreeChevronSlotWidth : root.treeChevronSlotWidth
  }
  // A loaded sheet knows emptiness authoritatively; before a branch is opened
  // the backend's per-directory fact answers without another walk.
  function _treeFolderEmpty(row, split) {
    if (!row || row.isDir !== true) return false
    const path = String(row.path ?? "")
    const cache = root._treeCacheFor(split === true)[path]
    if (Array.isArray(cache)) return cache.length === 0
    return row.isEmpty === true || row.empty === true
  }

  function _treeSetCache(split, value) {
    if (split) root._splitTreeCache = value
    else root._treeCache = value
  }
  function _treeSetExpanded(split, value) {
    if (split) root._splitTreeExpanded = value
    else root._treeExpanded = value
  }
  function _treeSetTruncated(split, value) {
    if (split) root._splitTreeTruncated = value
    else root._treeTruncated = value
  }
  function _treeSetLoading(split, value) {
    if (split) root._splitTreeLoading = value
    else root._treeLoading = value
  }
  function _treeSetLoadingPath(split, value) {
    if (split) root._splitTreeLoadingPath = value
    else root._treeLoadingPath = value
  }

  function _treeOrderSignature(split) {
    const order = root._listingOrder(split)
    const hidden = split ? root.splitShowHidden : root.prefs.showHidden === true
    return order.signature + "|" + (hidden ? "1" : "0")
  }

  // Sort-option changes do not rescan child folders: the cached sheets are
  // already in memory, so reorder them and let the tree re-flatten.
  function _resortTreeCache(split) {
    const cache = root._treeCacheFor(split)
    const keys = Object.keys(cache)
    if (keys.length === 0) return
    const order = root._listingOrder(split)
    const next = Object.assign({}, cache)
    for (let i = 0; i < keys.length; i++) {
      const list = cache[keys[i]]
      if (Array.isArray(list))
        next[keys[i]] = FilePickerModel.sortRows(list,
          order.key, order.descending, order.options)
    }
    root._treeSetCache(split, next)
  }

  function _ensureTreeCachesSorted(split) {
    const signature = root._treeOrderSignature(split)
    if (split) {
      if (root._splitTreeOrderSig === signature) return
      root._splitTreeOrderSig = signature
    } else {
      if (root._treeOrderSig === signature) return
      root._treeOrderSig = signature
    }
    const pages = root._treePagesFor(split)
    const paths = Object.keys(pages)
    for (let i = 0; i < paths.length; i++) {
      if (pages[paths[i]]?.hasMore === true) {
        // A sort change invalidates server-side cursors; drop the tree cache
        // so open branches reload against the new ordering.
        root._clearTreeCache(split)
        return
      }
    }
    root._resortTreeCache(split)
  }

  // Stable sibling-sheet alternation: every sheet toggles two shades and a
  // child sheet starts opposite its parent, so expanding or collapsing a
  // branch never changes the background of surviving rows. When an odd-sized
  // sheet ends on the same shade as the row after it, that seam is marked and
  // drawn as a hairline in the opposite shade instead of recoloring the list.
  function _treeSheetColor(previousColor, index, parentColor) {
    if (index === 0)
      return parentColor < 0 ? 0 : (Number(parentColor) === 0 ? 1 : 0)
    return Number(previousColor) === 0 ? 1 : 0
  }

  function _appendTreeRows(out, list, depth, split, openingBranch, closingBranch,
                          parentColor, nextAfter, sheetPath, ends) {
    if (!Array.isArray(list) || depth > 32) return
    const outStart = out.length
    const sheet = String(sheetPath ?? "")
    const targetSplit = split === true
    const expanded = root._treeExpandedFor(targetSplit)
    const cache = root._treeCacheFor(targetSplit)
    const openingActive = targetSplit ? root._splitTreeOpening : root._treeOpening
    const openingPath = targetSplit ? root._splitTreeOpeningPath : root._treeOpeningPath
    const closingPath = targetSplit ? root._splitTreeClosingPath : root._treeClosingPath
    const modeClosing = targetSplit ? root._splitTreeModeClosing : root._treeModeClosing
    const sheetParent = parentColor === undefined ? -1 : Number(parentColor)
    let previousColor = -1
    for (let i = 0; i < list.length; i++) {
      const row = list[i]
      if (!row) continue
      const path = String(row.path ?? "")
      const isDir = row.isDir === true
      const isClosing = closingBranch === true
        || (modeClosing && depth > 0)
        || (closingPath !== "" && root._treePathDescends(path, closingPath))
      const isOpening = !modeClosing && (openingBranch === true
        || (openingActive && openingPath !== ""
          && root._treePathDescends(path, openingPath)))
      const isExpanded = isDir && expanded[path] === true
        && !modeClosing && closingPath !== path && !isClosing
      const stripe = root._treeSheetColor(previousColor, i, sheetParent)
      previousColor = stripe
      if (row.depth !== depth) row.depth = depth
      if (row.expanded !== isExpanded) row.expanded = isExpanded
      if (row.opening !== isOpening) row.opening = isOpening
      if (row.closing !== isClosing) row.closing = isClosing
      if (row.stripe !== stripe) row.stripe = stripe
      out.push(row)
      if (isDir && expanded[path] === true) {
        const children = cache[path]
        if (Array.isArray(children) && children.length > 0)
          root._appendTreeRows(out, children, depth + 1, targetSplit,
            isOpening, isClosing, stripe, -1, path, ends)
      }
    }
    if (sheet !== "" && out.length > outStart && Array.isArray(ends)) {
      const page = root._treePagesFor(targetSplit)[sheet]
      if (page !== undefined && page.hasMore === true)
        ends.push({ index: out.length - 1, sheet: sheet })
    }
  }

  function _treeRequestKey(split, prefetch, path) {
    if (split === true)
      return prefetch === true ? "splitTreePrefetch" : "splitTreeLoad:" + String(path ?? "")
    return prefetch === true ? "treePrefetch" : "treeLoad:" + String(path ?? "")
  }

  // Child sheets come from the same async backend listing as every folder,
  // bounded to the first kept entries after the server-side sort. The request
  // is interactive and tagged with its own replace key, so the UI thread never
  // waits on disk work and a hover prefetch cannot delay a real open.
  function _treeLoad(path, split, depth, prefetch) {
    const targetSplit = split === true
    const clean = String(path ?? "")
    if (clean === "") return
    const cache = root._treeCacheFor(targetSplit)
    if (cache[clean] !== undefined) return
    const loading = root._treeLoadingFor(targetSplit)
    const existing = loading[clean]
    const isPrefetch = prefetch === true
    // A real open may replace an in-flight hover prefetch for the same path;
    // two explicit opens for the same path share one request.
    if (existing !== undefined) {
      if (isPrefetch || existing?.prefetch !== true) return
    }
    const targetDepth = Math.max(0, Number(depth) || 0)
    const paneDir = targetSplit ? root.splitDir : root.dir
    const generation = targetSplit ? root._splitTreeGen : root._treeGen
    const paneGen = targetSplit ? root._splitGen : root._loadGen
    const requestId = ++root._treeRequestSeq
    const nextLoading = Object.assign({}, loading)
    nextLoading[clean] = { id: requestId, prefetch: isPrefetch }
    root._treeSetLoading(targetSplit, nextLoading)
    root._treeSetLoadingPath(targetSplit, clean)
    if (!isPrefetch) {
      root._request("cancelRead", {
        replaceKey: root._treeRequestKey(targetSplit, true)
      })
    }
    const order = root._listingOrder(targetSplit)
    const hidden = targetSplit ? root.splitShowHidden : root.prefs.showHidden === true
    root._request("list", {
      path: clean,
      showHidden: hidden,
      sortKey: order.key,
      sortDescending: order.descending,
      foldersFirst: order.options.foldersFirst,
      hiddenLast: order.options.hiddenLast,
      limit: root.treeChildLimit,
      replaceKey: root._treeRequestKey(targetSplit, isPrefetch, clean),
      watchSlot: (targetSplit ? "splitTree:" : "tree:") + clean
    }, result => {
      const owner = root._treeLoadingFor(targetSplit)[clean]
      if (!owner || owner.id !== requestId) return
      const stillSame = generation === (targetSplit ? root._splitTreeGen : root._treeGen)
        && paneGen === (targetSplit ? root._splitGen : root._loadGen)
        && paneDir === (targetSplit ? root.splitDir : root.dir)
      if (!stillSame) {
        const doneLoading = Object.assign({}, root._treeLoadingFor(targetSplit))
        if (doneLoading[clean]?.id === requestId) delete doneLoading[clean]
        root._treeSetLoading(targetSplit, doneLoading)
        return
      }
      let raw = Array.isArray(result?.entries) ? result.entries : []
      if (root.searchOpen && root.queryMode === "filter" && !targetSplit)
        raw = root._filterRows(raw, root.searchQuery)
      if (targetSplit && root.splitSearchOpen && root.splitQueryMode === "filter")
        raw = root._filterRows(raw, root.splitSearchQuery)
      const landingOrder = root._listingOrder(targetSplit)
      const sorted = FilePickerModel.sortRows(raw,
        landingOrder.key, landingOrder.descending, landingOrder.options)
      const cursor = String(result?.cursor ?? "")
      const snapshot = String(result?.snapshot ?? "")
      const paged = result?.hasMore === true && cursor !== ""
      const clipped = paged || sorted.length > root.treeChildLimit
      const keptCount = paged
        ? Math.min(sorted.length, root.treeChildLimit) : sorted.length
      const kept = []
      for (let i = 0; i < keptCount; i++) {
        const item = sorted[i]
        if (!item) continue
        const row = Object.assign({}, item)
        row.depth = targetDepth
        kept.push(row)
      }
      root._rememberRows(kept)
      const nextCache = Object.assign({}, root._treeCacheFor(targetSplit))
      nextCache[clean] = kept
      root._treeSetCache(targetSplit, nextCache)
      const nextPages = Object.assign({}, root._treePagesFor(targetSplit))
      nextPages[clean] = {
        cursor: cursor, snapshot: snapshot, hasMore: paged,
        loading: false, requestId: 0, depth: targetDepth
      }
      root._treeSetPages(targetSplit, nextPages)
      const nextTruncated = Object.assign({}, root._treeTruncatedFor(targetSplit))
      if (clipped) nextTruncated[clean] = true
      else delete nextTruncated[clean]
      root._treeSetTruncated(targetSplit, nextTruncated)
      const loadingAfter = Object.assign({}, root._treeLoadingFor(targetSplit))
      if (loadingAfter[clean]?.id === requestId) delete loadingAfter[clean]
      root._treeSetLoading(targetSplit, loadingAfter)
      if (result?.inGitRepo === true)
        root._requestGitSigns(clean, targetSplit, true)
      const openingHere = targetSplit
        ? (root._splitTreeOpening && root._splitTreeOpeningPath === clean)
        : (root._treeOpening && root._treeOpeningPath === clean)
      if (root._treeIsExpanded(clean, targetSplit)) {
        if (openingHere) {
          if (targetSplit) root._splitTreeOpenFade = kept.length > root.treeOpenAnimateMax
          else root._treeOpenFade = kept.length > root.treeOpenAnimateMax
        }
        const keepY = root._treeViewFor(targetSplit)?.contentY ?? 0
        root._syncTreeRows(targetSplit, keepY)
        root._pruneSelectionFor(targetSplit)
        if (openingHere) {
          if (targetSplit) splitTreeOpenTimer.restart()
          else treeOpenTimer.restart()
        }
        root._treeEnsureLoadedSoon(targetSplit)
      }
    }, error => {
      const owner = root._treeLoadingFor(targetSplit)[clean]
      if (!owner || owner.id !== requestId) return
      const doneLoading = Object.assign({}, root._treeLoadingFor(targetSplit))
      if (doneLoading[clean]?.id === requestId) delete doneLoading[clean]
      root._treeSetLoading(targetSplit, doneLoading)
      const stillSame = generation === (targetSplit ? root._splitTreeGen : root._treeGen)
        && paneGen === (targetSplit ? root._splitGen : root._loadGen)
        && paneDir === (targetSplit ? root.splitDir : root.dir)
      if (!stillSame || isPrefetch) return
      const code = String(error?.code ?? "")
      if (code === "cancelled" || code === "superseded") {
        // A newer request briefly won the lane; do not drop the branch the
        // user opened. Retry once the current Browse job settles.
        Qt.callLater(function() {
          if (!root._treeModeOn(targetSplit)) return
          if (!root._treeIsExpanded(clean, targetSplit)) return
          if (root._treeCacheFor(targetSplit)[clean] !== undefined) return
          if (root._treeLoadingFor(targetSplit)[clean] !== undefined) return
          if (paneDir !== (targetSplit ? root.splitDir : root.dir)) return
          if (paneGen !== (targetSplit ? root._splitGen : root._loadGen)) return
          if (generation !== (targetSplit ? root._splitTreeGen : root._treeGen)) return
          root._treeLoad(clean, targetSplit, targetDepth, false)
        })
        return
      }
      if (targetSplit) {
        root._splitTreeOpening = false
        root._splitTreeOpeningPath = ""
      } else {
        root._treeOpening = false
        root._treeOpeningPath = ""
      }
      root._showNotice(String(error?.message ?? "Could not read this folder"), true)
    })
  }

  function _treeLoadMore(path, split) {
    const targetSplit = split === true
    const clean = String(path ?? "")
    if (clean === "") return
    const pages = root._treePagesFor(targetSplit)
    const page = pages[clean]
    if (!page || page.hasMore !== true || page.loading === true) return
    if (page.cursor === "" || page.snapshot === undefined) return
    if (!root._treeModeOn(targetSplit)) return
    const rows = root._treeCacheFor(targetSplit)[clean]
    if (!Array.isArray(rows)) return
    const paneDir = targetSplit ? root.splitDir : root.dir
    const paneGen = targetSplit ? root._splitGen : root._loadGen
    const generation = targetSplit ? root._splitTreeGen : root._treeGen
    const requestId = ++root._treeRequestSeq
    const nextPages = Object.assign({}, pages)
    nextPages[clean] = Object.assign({}, page, { loading: true, requestId: requestId })
    root._treeSetPages(targetSplit, nextPages)
    const order = root._listingOrder(targetSplit)
    const hidden = targetSplit ? root.splitShowHidden : root.prefs.showHidden === true
    root._request("list", {
      path: clean,
      showHidden: hidden,
      sortKey: order.key,
      sortDescending: order.descending,
      foldersFirst: order.options.foldersFirst,
      hiddenLast: order.options.hiddenLast,
      limit: root.treeChildLimit,
      cursor: page.cursor,
      snapshot: page.snapshot,
      replaceKey: root._treeRequestKey(targetSplit, false, clean),
      watchSlot: (targetSplit ? "splitTree:" : "tree:") + clean
    }, result => {
      const livePage = root._treePagesFor(targetSplit)[clean]
      if (!livePage || livePage.requestId !== requestId) return
      const donePages = Object.assign({}, root._treePagesFor(targetSplit))
      donePages[clean] = Object.assign({}, livePage, { loading: false, requestId: 0 })
      root._treeSetPages(targetSplit, donePages)
      const stillSame = generation === (targetSplit ? root._splitTreeGen : root._treeGen)
        && paneGen === (targetSplit ? root._splitGen : root._loadGen)
        && paneDir === (targetSplit ? root.splitDir : root.dir)
      if (!stillSame || !root._treeModeOn(targetSplit)) return
      let raw = Array.isArray(result?.entries) ? result.entries : []
      if (root.searchOpen && root.queryMode === "filter" && !targetSplit)
        raw = root._filterRows(raw, root.searchQuery)
      if (targetSplit && root.splitSearchOpen && root.splitQueryMode === "filter")
        raw = root._filterRows(raw, root.splitSearchQuery)
      const landingOrder = root._listingOrder(targetSplit)
      const sorted = FilePickerModel.sortRows(raw,
        landingOrder.key, landingOrder.descending, landingOrder.options)
      const pageDepth = Number(livePage.depth) || 1
      const kept = []
      for (let i = 0; i < sorted.length; i++) {
        const item = sorted[i]
        if (!item) continue
        const row = Object.assign({}, item)
        row.depth = pageDepth
        kept.push(row)
      }
      root._rememberRows(kept)
      const currentRows = root._treeCacheFor(targetSplit)[clean] ?? []
      const nextCache = Object.assign({}, root._treeCacheFor(targetSplit))
      nextCache[clean] = currentRows.concat(kept)
      root._treeSetCache(targetSplit, nextCache)
      const cursor = String(result?.cursor ?? "")
      const hasMore = result?.hasMore === true && cursor !== ""
      const pageAfter = Object.assign({}, livePage, {
        cursor: cursor,
        snapshot: String(result?.snapshot ?? livePage.snapshot),
        hasMore: hasMore,
        loading: false,
        requestId: 0
      })
      const pagesAfter = Object.assign({}, root._treePagesFor(targetSplit))
      pagesAfter[clean] = pageAfter
      root._treeSetPages(targetSplit, pagesAfter)
      const nextTruncated = Object.assign({}, root._treeTruncatedFor(targetSplit))
      if (hasMore) nextTruncated[clean] = true
      else delete nextTruncated[clean]
      root._treeSetTruncated(targetSplit, nextTruncated)
      if (result?.inGitRepo === true)
        root._requestGitSigns(clean, targetSplit, true)
      if (root._treeIsExpanded(clean, targetSplit)) {
        const keepY = root._treeViewFor(targetSplit)?.contentY ?? 0
        root._syncTreeRows(targetSplit, keepY)
        root._pruneSelectionFor(targetSplit)
        root._treeEnsureLoadedSoon(targetSplit)
      }
    }, error => {
      const livePage = root._treePagesFor(targetSplit)[clean]
      if (!livePage || livePage.requestId !== requestId) return
      const donePages = Object.assign({}, root._treePagesFor(targetSplit))
      donePages[clean] = Object.assign({}, livePage, { loading: false, requestId: 0 })
      root._treeSetPages(targetSplit, donePages)
      const stillSame = generation === (targetSplit ? root._splitTreeGen : root._treeGen)
        && paneGen === (targetSplit ? root._splitGen : root._loadGen)
        && paneDir === (targetSplit ? root.splitDir : root.dir)
      if (!stillSame || !root._treeModeOn(targetSplit)) return
      const code = String(error?.code ?? "")
      if (code === "stale-listing") {
        const nextCache = Object.assign({}, root._treeCacheFor(targetSplit))
        delete nextCache[clean]
        root._treeSetCache(targetSplit, nextCache)
        const nextPages = Object.assign({}, root._treePagesFor(targetSplit))
        delete nextPages[clean]
        root._treeSetPages(targetSplit, nextPages)
        const nextTruncated = Object.assign({}, root._treeTruncatedFor(targetSplit))
        delete nextTruncated[clean]
        root._treeSetTruncated(targetSplit, nextTruncated)
        if (root._treeIsExpanded(clean, targetSplit))
          root._treeLoad(clean, targetSplit, Number(livePage.depth) || 1, false)
        return
      }
      root._showNotice(String(error?.message ?? "Could not load more entries"), true)
    })
  }

  function _treeEnsureLoadedSoon(split) {
    const targetSplit = split === true
    if (targetSplit) {
      if (root._treeEnsurePendingSplit) return
      root._treeEnsurePendingSplit = true
      Qt.callLater(function() {
        root._treeEnsurePendingSplit = false
        root._treeEnsureLoaded(true)
      })
    } else {
      if (root._treeEnsurePendingMain) return
      root._treeEnsurePendingMain = true
      Qt.callLater(function() {
        root._treeEnsurePendingMain = false
        root._treeEnsureLoaded(false)
      })
    }
  }

  function _treeEnsureLoaded(split) {
    const targetSplit = split === true
    if (!root._treeModeOn(targetSplit)) return
    const view = root._treeViewFor(targetSplit)
    const display = targetSplit ? root._splitViewModelRows : root._viewModelRows
    if (!view || display.length === 0 || view.contentHeight <= 0) return
    const probeY = view.contentY + Math.max(1,
      Math.min(Math.max(1, view.height - 2), view.contentHeight - 1))
    const bottom = view.indexAt(2, probeY)
    if (bottom < 0) return
    const top = view.indexAt(2, view.contentY + 2)
    const first = top < 0 ? bottom : top
    const endsForPane = targetSplit ? root._splitTreeEnds : root._mainTreeEnds
    const pages = root._treePagesFor(targetSplit)
    for (let i = 0; i < endsForPane.length; i++) {
      const end = endsForPane[i]
      if (end.index > bottom + 6 || end.index < first - 100) continue
      const sheet = String(end.sheet ?? "")
      const page = pages[sheet]
      if (page && page.hasMore === true && !page.loading
          && page.cursor !== "")
        root._treeLoadMore(sheet, targetSplit)
    }
  }

  function _treePrefetch(row, split) {
    const targetSplit = split === true
    if (!root._treeModeOn(targetSplit) || !row || row.isDir !== true) return
    const path = String(row.path ?? "")
    if (path === "" || root._treeIsExpanded(path, targetSplit)) return
    if (root._treeFolderEmpty(row, targetSplit)) return
    if (root._treeCacheFor(targetSplit)[path] !== undefined) return
    if (root._treeLoadingFor(targetSplit)[path] !== undefined) return
    root._treePrefetchPending = {
      path: path,
      split: targetSplit,
      depth: root._treeRowDepth(row, targetSplit) + 1
    }
    treePrefetchTimer.restart()
  }

  function _treePrefetchCancel(row, split) {
    const pending = root._treePrefetchPending
    if (!pending || !row) return
    if (pending.path === String(row.path ?? "")
        && pending.split === (split === true)) {
      root._treePrefetchPending = null
      treePrefetchTimer.stop()
    }
  }

  function _runTreePrefetch() {
    const pending = root._treePrefetchPending
    root._treePrefetchPending = null
    if (!pending) return
    if (!root._treeModeOn(pending.split)) return
    if (root._treeIsExpanded(pending.path, pending.split)) return
    if (root._treeCacheFor(pending.split)[pending.path] !== undefined) return
    if (root._treeLoadingFor(pending.split)[pending.path] !== undefined) return
    root._treeLoad(pending.path, pending.split, pending.depth, true)
  }

  function _treeSyncView(split, keepY) {
    if (split === true) root._syncSplitRows()
    else root._syncRows()
    root._restoreTreeHold(split, keepY)
  }

  function _syncTreeRows(split, keepY) {
    if (split === true) root._syncSplitRows()
    else root._syncRows()
    if (keepY !== undefined) {
      root._restoreTreeHold(split, keepY)
      Qt.callLater(function() { root._restoreTreeHold(split, keepY) })
    }
  }

  function _restoreTreeHold(split, fallbackY) {
    const view = root._treeViewFor(split)
    if (!view) return
    const hold = split ? root._splitTreeHold : root._treeHold
    const heldY = split ? root._splitTreeHoldY : root._treeHoldY
    const target = hold ? heldY
      : (fallbackY !== undefined ? fallbackY : undefined)
    if (target === undefined) return
    const maxY = root._viewMaxScroll(view)
    const minY = root._viewMinScroll(view)
    const y = Math.max(minY, Math.min(maxY, target))
    if (Math.abs(view.contentY - y) > 0.5) view.contentY = y
  }

  function _commitPendingTreeClose(split) {
    const targetSplit = split === true
    const closing = targetSplit ? root._splitTreeClosingPath : root._treeClosingPath
    if (closing === "") return ""
    const nextExpanded = Object.assign({}, root._treeExpandedFor(targetSplit))
    delete nextExpanded[closing]
    root._treeSetExpanded(targetSplit, nextExpanded)
    if (targetSplit) {
      root._splitTreeClosingPath = ""
      root._splitTreeHold = false
      splitTreeCloseTimer.stop()
    } else {
      root._treeClosingPath = ""
      root._treeHold = false
      treeCloseTimer.stop()
    }
    return closing
  }

  function _toggleTreeRow(row, split) {
    const targetSplit = split === true
    if (!row || row.isDir !== true || !root._treeModeOn(targetSplit)) return
    const path = String(row.path ?? "")
    if (path === "") return
    if (root._treeFolderEmpty(row, targetSplit)
        && !root._treeIsExpanded(path, targetSplit))
      return
    if ((targetSplit ? root._splitTreeClosingPath : root._treeClosingPath) !== "")
      root._commitPendingTreeClose(targetSplit)
    const view = root._treeViewFor(targetSplit)
    const keepY = view ? view.contentY : 0
    if (root._treeIsExpanded(path, targetSplit)) {
      const cache = root._treeCacheFor(targetSplit)[path]
      const animating = MotionPolicy.enabled
        && Array.isArray(cache) && cache.length > 0
        && cache.length <= root.treeAnimateMax
      if (!animating) {
        root._collapseTreeNow(path, targetSplit, keepY)
        return
      }
      if (targetSplit) {
        root._splitTreeOpening = false
        root._splitTreeOpeningPath = ""
        splitTreeOpenTimer.stop()
        root._splitTreeClosingPath = path
        root._splitTreeHoldY = keepY
        root._splitTreeHold = true
      } else {
        root._treeOpening = false
        root._treeOpeningPath = ""
        treeOpenTimer.stop()
        root._treeClosingPath = path
        root._treeHoldY = keepY
        root._treeHold = true
      }
      root._syncTreeRows(targetSplit, keepY)
      if (targetSplit) splitTreeCloseTimer.restart()
      else treeCloseTimer.restart()
      return
    }
    const cached = root._treeCacheFor(targetSplit)[path]
    const depth = root._treeRowDepth(row, targetSplit) + 1
    if (targetSplit) splitTreeOpenTimer.stop()
    else treeOpenTimer.stop()
    const nextExpanded = Object.assign({}, root._treeExpandedFor(targetSplit))
    nextExpanded[path] = true
    root._treeSetExpanded(targetSplit, nextExpanded)
    if (targetSplit) {
      root._splitTreeClosingPath = ""
      root._splitTreeOpening = true
      root._splitTreeOpeningPath = path
      root._splitTreeOpenFade = Array.isArray(cached)
        && cached.length > root.treeOpenAnimateMax
    } else {
      root._treeClosingPath = ""
      root._treeOpening = true
      root._treeOpeningPath = path
      root._treeOpenFade = Array.isArray(cached)
        && cached.length > root.treeOpenAnimateMax
    }
    root._syncTreeRows(targetSplit, keepY)
    if (cached !== undefined) {
      root._pruneSelectionFor(targetSplit)
      root._treeEnsureLoadedSoon(targetSplit)
      if (targetSplit) splitTreeOpenTimer.restart()
      else treeOpenTimer.restart()
      return
    }
    root._treeLoad(path, targetSplit, depth, false)
  }

  function _collapseTreeNow(path, split, keepY) {
    const nextExpanded = Object.assign({}, root._treeExpandedFor(split))
    delete nextExpanded[path]
    root._treeSetExpanded(split, nextExpanded)
    if (split) {
      root._splitTreeOpening = false
      root._splitTreeOpeningPath = ""
      root._splitTreeClosingPath = ""
      root._splitTreeHold = false
      splitTreeOpenTimer.stop()
      splitTreeCloseTimer.stop()
    } else {
      root._treeOpening = false
      root._treeOpeningPath = ""
      root._treeClosingPath = ""
      root._treeHold = false
      treeOpenTimer.stop()
      treeCloseTimer.stop()
    }
    root._syncTreeRows(split, keepY)
    root._pruneSelectionFor(split)
    root._clampTreeScroll(split)
  }

  function _finishTreeClose(split) {
    const targetSplit = split === true
    const path = targetSplit ? root._splitTreeClosingPath : root._treeClosingPath
    if (path === "") return
    const view = root._treeViewFor(targetSplit)
    const keepY = view ? view.contentY : 0
    const nextExpanded = Object.assign({}, root._treeExpandedFor(targetSplit))
    delete nextExpanded[path]
    root._treeSetExpanded(targetSplit, nextExpanded)
    if (targetSplit) {
      root._splitTreeClosingPath = ""
      root._splitTreeHoldY = keepY
      root._splitTreeHold = true
      splitTreeCloseTimer.stop()
    } else {
      root._treeClosingPath = ""
      root._treeHoldY = keepY
      root._treeHold = true
      treeCloseTimer.stop()
    }
    root._syncTreeRows(targetSplit, keepY)
    root._pruneSelectionFor(targetSplit)
    Qt.callLater(function() { Qt.callLater(function() {
      const closing = targetSplit ? root._splitTreeClosingPath : root._treeClosingPath
      const modeClosing = targetSplit ? root._splitTreeModeClosing : root._treeModeClosing
      if (closing !== "" || modeClosing) return
      if (targetSplit) root._splitTreeHold = false
      else root._treeHold = false
      root._clampTreeScroll(targetSplit)
    }) })
  }

  function _beginTreeModeClose(split) {
    const targetSplit = split === true
    const expanded = root._treeExpandedFor(targetSplit)
    const view = root._treeViewFor(targetSplit)
    const rowsOnScreen = targetSplit ? root._splitViewModelRows : root._viewModelRows
    const closeNow = !root._treeEligible(targetSplit)
      || Object.keys(expanded).length === 0
      || rowsOnScreen.length > root.treeAnimateMax
      || !MotionPolicy.enabled
    if (closeNow) {
      root._closeTreeModeNow(targetSplit)
      return
    }
    if ((targetSplit ? root._splitTreeClosingPath : root._treeClosingPath) !== "")
      root._commitPendingTreeClose(targetSplit)
    const keepY = view ? view.contentY : 0
    if (targetSplit) {
      root._splitTreeModeClosing = true
      root._splitTreeOpening = false
      root._splitTreeOpeningPath = ""
      root._splitTreeOpenFade = false
      root._splitTreeClosingPath = ""
      root._splitTreeHoldY = keepY
      root._splitTreeHold = true
      splitTreeOpenTimer.stop()
      splitTreeCloseTimer.stop()
    } else {
      root._treeModeClosing = true
      root._treeOpening = false
      root._treeOpeningPath = ""
      root._treeOpenFade = false
      root._treeClosingPath = ""
      root._treeHoldY = keepY
      root._treeHold = true
      treeOpenTimer.stop()
      treeCloseTimer.stop()
    }
    root._syncTreeRows(targetSplit, keepY)
    if (targetSplit) splitTreeModeTimer.restart()
    else treeModeTimer.restart()
  }

  function _finishTreeModeClose(split) {
    const targetSplit = split === true
    if (!(targetSplit ? root._splitTreeModeClosing : root._treeModeClosing)) return
    if (targetSplit) {
      root._splitTreeModeClosing = false
      root._splitTreeExpanded = ({})
      splitTreeModeTimer.stop()
    } else {
      root._treeModeClosing = false
      root._treeExpanded = ({})
      treeModeTimer.stop()
    }
    root._syncTreeRows(targetSplit)
    root._pruneSelectionFor(targetSplit)
    Qt.callLater(function() { Qt.callLater(function() {
      const closing = targetSplit ? root._splitTreeClosingPath : root._treeClosingPath
      const modeClosing = targetSplit ? root._splitTreeModeClosing : root._treeModeClosing
      if (closing !== "" || modeClosing) return
      if (targetSplit) root._splitTreeHold = false
      else root._treeHold = false
      root._clampTreeScroll(targetSplit)
    }) })
  }

  function _closeTreeModeNow(split) {
    const targetSplit = split === true
    if (targetSplit) {
      splitTreeModeTimer.stop()
      splitTreeOpenTimer.stop()
      splitTreeCloseTimer.stop()
      root._splitTreeModeClosing = false
      root._splitTreeOpening = false
      root._splitTreeOpeningPath = ""
      root._splitTreeClosingPath = ""
      root._splitTreeExpanded = ({})
      root._splitTreeHold = false
    } else {
      treeModeTimer.stop()
      treeOpenTimer.stop()
      treeCloseTimer.stop()
      root._treeModeClosing = false
      root._treeOpening = false
      root._treeOpeningPath = ""
      root._treeClosingPath = ""
      root._treeExpanded = ({})
      root._treeHold = false
    }
    root._syncTreeRows(targetSplit)
    root._pruneSelectionFor(targetSplit)
    root._clampTreeScroll(targetSplit)
    Qt.callLater(function() { root._clampTreeScroll(targetSplit) })
  }

  function _clampTreeScroll(split) {
    if (split === true) root._clampSplitScroll()
    else root._clampScroll()
  }

  function _clearTreeCache(split) {
    const targetSplit = split === true
    const watchPrefix = targetSplit ? "splitTree:" : "tree:"
    const cachedPaths = Object.keys(root._treeCacheFor(targetSplit))
    const loadingPaths = Object.keys(root._treeLoadingFor(targetSplit))
    const pages = root._treePagesFor(targetSplit)
    const pageLoadingPaths = Object.keys(pages).filter(path =>
      pages[path]?.loading === true)
    const active = root.prefs.tree === true || cachedPaths.length > 0
      || loadingPaths.length > 0 || pageLoadingPaths.length > 0
    treePrefetchTimer.stop()
    root._treePrefetchPending = null
    root._treeEmptyTipOpen = false
    root._treeEmptyTipAnchor = null
    if (targetSplit) root._splitTreeEnds = []
    else root._mainTreeEnds = []
    if (targetSplit) {
      root._splitTreeGen += 1
      root._splitTreeCache = ({})
      root._splitTreeExpanded = ({})
      root._splitTreeTruncated = ({})
      root._splitTreePages = ({})
      root._splitTreeLoading = ({})
      root._splitTreeLoadingPath = ""
      root._splitTreeOpening = false
      root._splitTreeOpeningPath = ""
      root._splitTreeOpenFade = false
      root._splitTreeClosingPath = ""
      root._splitTreeModeClosing = false
      root._splitTreeHold = false
      splitTreeModeTimer.stop()
      splitTreeOpenTimer.stop()
      splitTreeCloseTimer.stop()
      root._splitTreeOrderSig = ""
      if (active) {
        root._request("cancelRead", { replaceKey: "splitTreePrefetch" })
        for (let i = 0; i < loadingPaths.length; i++) {
          root._request("cancelRead", {
            replaceKey: root._treeRequestKey(true, false, loadingPaths[i])
          })
          root._request("unwatch", { watchSlot: watchPrefix + loadingPaths[i] })
        }
        for (let i = 0; i < pageLoadingPaths.length; i++)
          root._request("cancelRead", {
            replaceKey: root._treeRequestKey(true, false, pageLoadingPaths[i])
          })
        for (let i = 0; i < cachedPaths.length; i++)
          root._request("unwatch", { watchSlot: watchPrefix + cachedPaths[i] })
      }
    } else {
      root._treeGen += 1
      root._treeCache = ({})
      root._treeExpanded = ({})
      root._treeTruncated = ({})
      root._treePages = ({})
      root._treeLoading = ({})
      root._treeLoadingPath = ""
      root._treeOpening = false
      root._treeOpeningPath = ""
      root._treeOpenFade = false
      root._treeClosingPath = ""
      root._treeModeClosing = false
      root._treeHold = false
      treeModeTimer.stop()
      treeOpenTimer.stop()
      treeCloseTimer.stop()
      root._treeOrderSig = ""
      if (active) {
        root._request("cancelRead", { replaceKey: "treePrefetch" })
        for (let i = 0; i < loadingPaths.length; i++) {
          root._request("cancelRead", {
            replaceKey: root._treeRequestKey(false, false, loadingPaths[i])
          })
          root._request("unwatch", { watchSlot: watchPrefix + loadingPaths[i] })
        }
        for (let i = 0; i < pageLoadingPaths.length; i++)
          root._request("cancelRead", {
            replaceKey: root._treeRequestKey(false, false, pageLoadingPaths[i])
          })
        for (let i = 0; i < cachedPaths.length; i++)
          root._request("unwatch", { watchSlot: watchPrefix + cachedPaths[i] })
      }
    }
  }

  function _resetTreeState(split, keepCache) {
    const targetSplit = split === true
    if (keepCache === true) {
      if (targetSplit) {
        root._splitTreeExpanded = ({})
        root._splitTreeTruncated = ({})
        root._splitTreePages = ({})
        root._splitTreeLoading = ({})
        root._splitTreeLoadingPath = ""
        root._splitTreeOpening = false
        root._splitTreeOpeningPath = ""
        root._splitTreeOpenFade = false
        root._splitTreeClosingPath = ""
        root._splitTreeModeClosing = false
        root._splitTreeHold = false
        splitTreeModeTimer.stop()
        splitTreeOpenTimer.stop()
        splitTreeCloseTimer.stop()
      } else {
        root._treeExpanded = ({})
        root._treeTruncated = ({})
        root._treePages = ({})
        root._treeLoading = ({})
        root._treeLoadingPath = ""
        root._treeOpening = false
        root._treeOpeningPath = ""
        root._treeOpenFade = false
        root._treeClosingPath = ""
        root._treeModeClosing = false
        root._treeHold = false
        treeModeTimer.stop()
        treeOpenTimer.stop()
        treeCloseTimer.stop()
      }
      return
    }
    root._clearTreeCache(targetSplit)
  }

  function _handleTreePrefChange() {
    const on = root.prefs.tree === true
    if (on === root._treePrefOn) return false
    root._treePrefOn = on
    root._treeEmptyTipOpen = false
    root._treeEmptyTipAnchor = null
    treePrefetchTimer.stop()
    root._treePrefetchPending = null
    if (!on) {
      // Leaving tree mode collapses the visible branches over the motion
      // beat instead of snapping the nested rows away in one frame.
      root._beginTreeModeClose(false)
      root._beginTreeModeClose(true)
    } else {
      // Re-enabling while the close tween still runs keeps the branches open.
      if (root._treeModeClosing || root._splitTreeModeClosing) {
        root._treeModeClosing = false
        root._splitTreeModeClosing = false
        treeModeTimer.stop()
        splitTreeModeTimer.stop()
        root._treeHold = false
        root._splitTreeHold = false
        root._syncTreeRows(false)
        root._syncTreeRows(true)
      }
    }
    return true
  }

  // Navigation clears the previous listing before asking the backend. The
  // window shows its own empty state for the few milliseconds until the first
  // streamed batch lands, instead of showing the old folder's rows.
  // The model carries structural identity; delegates read the row facts from
  // the displayed array. Keep surviving delegates across streamed inserts.
  function _syncPathModel(model, previous, out, sections, forceReset) {
    if (forceReset) {
      model.clear()
      if (out.length === 0) return
      const added = []
      for (let i = 0; i < out.length; i++) {
        added.push({
          path: String(out[i].path ?? ""),
          section: sections ? String(sections[i] ?? "") : ""
        })
      }
      model.insert(0, added)
      return
    }
    for (const edit of Listing.pathModelEdits(previous, out)) {
      if (edit.kind === "insert") {
        const added = []
        for (let i = edit.index; i < edit.index + edit.count; i++) {
          added.push({
            path: String(out[i].path ?? ""),
            section: sections ? String(sections[i] ?? "") : ""
          })
        }
        model.insert(edit.index, added)
      } else if (edit.kind === "remove") model.remove(edit.index, edit.count)
      else model.move(edit.index, edit.to, 1)
    }
  }

  function _sectionMapChanged(previous, next) {
    if (!previous || !next) return false
    for (const key in previous) {
      if (Object.prototype.hasOwnProperty.call(next, key)
          && next[key] !== previous[key]) return true
    }
    return false
  }

  function _syncPaneModel(model, rows, split) {
    const groupKey = root._paneGroupKey(split)
    const viewMode = split ? root.splitViewMode : root.mainViewMode
    const treeOn = root._treeModeOn(split)
    const treeClosing = split ? root._splitTreeModeClosing : root._treeModeClosing
    const treeProjection = treeOn || treeClosing
    const details = !treeProjection && groupKey !== "none" && viewMode === "details"
    const shape = treeProjection
      ? "none"
      : groupKey === "none" ? "none"
      : (details ? "details:" + groupKey : "grid:" + groupKey)
    const previousShape = split ? root._splitModelShape : root._mainModelShape
    const previousRows = split ? root._splitViewModelRows : root._viewModelRows
    const groupOptions = Object.assign({}, root._groupOptions(split), {
      collapsed: split ? root._splitCollapsedGroups : root._mainCollapsedGroups
    })
    let displayRows = rows
    let sections = null
    let groups = []
    let treeEnds = []
    if (treeProjection) {
      root._ensureTreeCachesSorted(split)
      const projected = []
      root._appendTreeRows(projected, rows, 0, split, false, false, -1, -1, "", treeEnds)
      for (let i = 0; i < projected.length; i++) {
        const row = projected[i]
        if (!row) continue
        const prev = i > 0 ? projected[i - 1] : null
        const seam = prev !== null && prev !== undefined
          && Number(row.stripe ?? 0) === Number(prev.stripe ?? 0)
        if (row.treeSeam !== seam) row.treeSeam = seam
      }
      displayRows = projected
    } else if (groupKey !== "none" && details) {
      const projected = Grouping.projectSections(rows, groupKey, groupOptions)
      displayRows = projected.rows
      sections = projected.labels
      groups = projected.groups
    } else if (groupKey !== "none") {
      const projected = Grouping.projectDisplay(rows, groupKey, groupOptions)
      displayRows = projected.display
      groups = projected.groups
    }
    const nextSections = details ? root._sectionLabelMap(displayRows, sections) : null
    const previousSections = split ? root._splitSectionMap : root._mainSectionMap
    let forceReset = previousShape !== shape
    if (!forceReset && details
        && root._sectionMapChanged(previousSections, nextSections))
      forceReset = true
    if (split) {
      root._splitGroups = groups
      root._splitGroupsRevision = root._splitGroupsRevision + 1
      root._splitModelShape = shape
      root._splitSectionMap = nextSections ?? ({})
      root._renderedSplitGroupKey = groupKey
    } else {
      root._mainGroups = groups
      root._mainGroupsRevision = root._mainGroupsRevision + 1
      root._mainModelShape = shape
      root._mainSectionMap = nextSections ?? ({})
      root._renderedMainGroupKey = groupKey
    }
    root._syncPathModel(model, previousRows, displayRows, sections, forceReset)
    if (split) {
      root._splitViewModelRows = displayRows
      root._splitTreeEnds = treeEnds
    } else {
      root._viewModelRows = displayRows
      root._mainTreeEnds = treeEnds
    }
    const chunks = groupKey !== "none" && !details && !treeProjection
      ? Grouping.projectChunks(rows, groupKey, groupOptions) : []
    if (split) root._splitChunks = chunks
    else root._mainChunks = chunks
    if (groupKey !== "none" && !details && !treeProjection && !root._groupAnimating)
      root._scheduleGroupedRelayout(split)
  }

  function _syncRows() {
    const rows = root._mergeStagedRows(root.rows, root._pendingRows, false)
    root._syncPaneModel(root.viewModel, rows, false)
    root._startOutputFades()
  }

  function _syncSplitRows() {
    const rows = root._mergeStagedRows(root.splitRows, root._splitPendingRows, true)
    root._syncPaneModel(root.splitViewModel, rows, true)
    root._startOutputFades()
  }

  function _isRealDisplayRow(row) {
    return row !== null && row !== undefined && row.pending !== true
      && row.groupHeader !== true && row.collapsedPlaceholder !== true
  }

  function _renderEntryFor(rows, index) {
    const row = rows?.[index]
    if (!row || row.groupHeader === true || row.collapsedPlaceholder === true)
      return { name: "", path: "" }
    return row
  }

  function _toggleGroupCollapsed(split, groupId) {
    const id = String(groupId ?? "")
    if (id === "") return
    if (split) {
      const next = Object.assign({}, root._splitCollapsedGroups)
      if (next[id] === true) delete next[id]
      else next[id] = true
      root._splitCollapsedGroups = next
    } else {
      const next = Object.assign({}, root._mainCollapsedGroups)
      if (next[id] === true) delete next[id]
      else next[id] = true
      root._mainCollapsedGroups = next
    }
    root._groupAnimating = true
    root._groupAnimTimer.restart()
    if (split) root._syncSplitRows()
    else root._syncRows()
  }

  function _registerGroupHeader(item) {
    if (!item) return
    root._groupHeaderBands = root._groupHeaderBands.filter(band => band !== item)
      .concat([item])
  }

  function _unregisterGroupHeader(item) {
    root._groupHeaderBands = root._groupHeaderBands.filter(band => band !== item)
  }

  function _groupHeaderAt(x, y, split, host) {
    const bands = root._groupHeaderBands
    for (let i = 0; i < bands.length; i++) {
      const band = bands[i]
      if (!band || !band.visible || band.splitPane !== split) continue
      const local = band.mapFromItem(host, x, y)
      if (local.x >= 0 && local.y >= 0
          && local.x < band.width && local.y < band.height)
        return band
    }
    return null
  }

  function _prepareDetailGroupHeader(band) {
    if (!band) return
    const split = band.splitPane === true
    const groups = split ? root._splitGroups : root._mainGroups
    const label = String(band.sectionText ?? "")
    let found = null
    for (let i = 0; i < groups.length; i++) {
      if (String(groups[i].label ?? "") === label) {
        found = groups[i]
        break
      }
    }
    band.groupId = found ? String(found.id ?? "") : ""
    band.groupCount = found ? Number(found.count) || 0 : 0
    band.collapsed = found ? found.collapsed === true : false
    band.first = !found || groups.length === 0
      || String(groups[0].label ?? "") === label
  }

  function _dataRowIndexForDisplayRow(row, split) {
    if (!root._isRealDisplayRow(row)) return -1
    const index = split ? root._splitRowIndex : root._rowIndex
    return index.byKey[root._rowIdentity(row)] ?? -1
  }

  function _displayRangeRows(fromDataIndex, toDataIndex, split) {
    const display = split ? root._splitViewModelRows : root._viewModelRows
    const from = root._displayRowIndex(fromDataIndex, split)
    const to = root._displayRowIndex(toDataIndex, split)
    if (from < 0 || to < 0) return null
    const lo = Math.min(from, to)
    const hi = Math.max(from, to)
    const out = []
    for (let i = lo; i <= hi; i++) {
      const row = display[i]
      if (root._isRealDisplayRow(row)) out.push(row)
    }
    return out
  }

  function _stagedRows(path, showHidden, split) {
    let entries = FileManagerBackend.stagedOutputs[path] ?? []
    const finishing = root._outputFades.filter(fade => fade.directory === path)
    if (finishing.length > 0) {
      const actual = new Set((split ? root.splitRows : root.rows).map(row => row.path))
      const staged = new Map(entries.map(row => [row.path, row]))
      for (const fade of finishing) {
        for (const [target, row] of fade.entries) {
          if (actual.has(target)) staged.delete(row.path)
          else staged.set(row.path, row)
        }
      }
      entries = Array.from(staged.values())
    }
    return showHidden ? entries : entries.filter(row => row.hidden !== true)
  }

  property Component _outputFadeComponent: Component {
    QtObject {
      id: fade
      required property string directory
      required property var entries
      property real amount: root._stagedInkOpacity
      property bool started: false
      property NumberAnimation animation: NumberAnimation {
        target: fade
        property: "amount"
        to: 1
        duration: MotionPolicy.duration(Ui.fastMs)
        easing.type: Easing.OutCubic
        onFinished: root._removeOutputFade(fade)
      }

      function start() {
        fade.started = true
        fade.animation.start()
      }
    }
  }

  function _queueOutputFades(outputs) {
    const folders = new Map()
    for (const output of outputs) {
      const directory = FilePickerModel.parentPath(output.path)
      if ((root.trashOpen || root.dir !== directory)
          && (!root.splitOpen || root.splitDir !== directory)) continue
      if (!folders.has(directory)) folders.set(directory, new Map())
      folders.get(directory).set(output.path, output.entry)
    }
    if (folders.size === 0) return
    const fades = root._outputFades.slice()
    for (const [directory, entries] of folders)
      fades.push(root._outputFadeComponent.createObject(root, {
        directory: directory, entries: entries
      }))
    root._outputFades = fades
    root._startOutputFades()
  }

  function _startOutputFades() {
    for (const fade of root._outputFades) {
      const main = !root.trashOpen && root.dir === fade.directory
      const split = root.splitOpen && root.splitDir === fade.directory
      if (!main && !split) {
        root._removeOutputFade(fade)
      } else if (!fade.started
          && (!main || root.baseEntries.some(row => fade.entries.has(row.path)))
          && (!split || root.splitBaseEntries.some(row => fade.entries.has(row.path)))) {
        fade.start()
      }
    }
  }

  function _removeOutputFade(fade) {
    root._outputFades = root._outputFades.filter(item => item !== fade)
    fade.destroy()
  }

  function _entryInkOpacity(entry) {
    // Hidden entries already inherit 70% opacity from the content group.
    return entry.hidden === true ? 1 : root._outputInkOpacity(entry)
  }

  function _outputInkOpacity(entry) {
    if (entry.pending === true) return root._stagedInkOpacity
    if (MotionPolicy.enabled) {
      const fade = root._outputFades.find(item => item.entries.has(entry.path))
      if (fade) return fade.amount
    }
    return 1
  }

  function _mergeStagedRows(rows, staged, split) {
    if (!staged?.length) return rows
    const order = root._listingOrder(split)
    return FilePickerModel.mergeRows(rows, staged, order.key, order.descending, order.options)
  }

  function _displayRowIndex(index, split) {
    const displayIndex = split ? root._splitDisplayIndex : root._displayIndex
    const rows = split ? root.splitRows : root.rows
    return displayIndex === null ? index : displayIndex[root._rowIdentity(rows[index])] ?? -1
  }

  // Return null for a staged row and -1 for empty space. Hit handling uses
  // the real row index so sorting output cannot redirect file actions.
  function _interactiveRowIndex(index, split) {
    const display = split ? root._splitViewModelRows : root._viewModelRows
    const row = display[index]
    if (!row) return -1
    if (row.groupHeader === true) return -2
    if (row.pending === true) return null
    const rowIndex = split ? root._splitRowIndex : root._rowIndex
    return rowIndex.byKey[root._rowIdentity(row)] ?? -1
  }

  function _listingOrder(split) {
    const key = split ? root.splitSortKey : root.prefs.sortKey
    const descending = split ? root.splitSortDescending : root.prefs.sortDescending === true
    const options = root._sortOptions()
    return {
      key: key, descending: descending, options: options,
      signature: [key, descending, options.foldersFirst, options.hiddenLast].join(":")
    }
  }

  property var _pendingListing: null
  property var _pendingSplitListing: null
  property var _coldFadeWaiters: []
  readonly property bool _coldFadePending: root.controller?.coldFadePending === true

  function _whenColdFadeDone(callback) {
    if (!root._coldFadePending) {
      callback()
      return
    }
    root._coldFadeWaiters = root._coldFadeWaiters.concat([callback])
  }

  property Connections _coldFadeConnection: Connections {
    target: root.controller
    function onColdFadeFinished() {
      const waiters = root._coldFadeWaiters
      root._coldFadeWaiters = []
      for (let i = 0; i < waiters.length; i++) waiters[i]()
      if (root._pendingListing !== null)
        root._flushListing(root._pendingListing, false)
      if (root._pendingSplitListing !== null)
        root._flushListing(root._pendingSplitListing, true)
    }
  }

  property FrameAnimation _listingFrame: FrameAnimation {
    running: root._pendingListing !== null || root._pendingSplitListing !== null
    onTriggered: {
      const elapsedMs = frameTime * 1000
      root._publishListingFrame(root._pendingListing, false, elapsedMs)
      root._publishListingFrame(root._pendingSplitListing, true, elapsedMs)
    }
  }

  function _publishListingFrame(stream, split, elapsedMs) {
    if (stream === null || root._coldFadePending) return
    // Publishing rebuilds pane projections. Grow the batch with the
    // listing, and bound the wait for a stream delivering small batches.
    const target = Math.min(4096, Math.max(512, stream.entries.length / 3))
    stream.pendingAge += elapsedMs
    if (!stream.live() || stream.pending.length >= target || stream.pendingAge >= 90)
      root._flushListing(stream, split)
  }

  function _queueListing(stream, message, split) {
    const entries = message.entries
    if (!Array.isArray(entries) || entries.length === 0) return
    // Hold the first streamed batches until the cold fade finishes so row
    // projections, delegates and thumbnail requests cannot stall it.
    if (stream.paint && stream.entries.length === 0 && !root._coldFadePending) {
      root._mergeListing(stream, entries, split)
      return
    }
    if (stream.pending.length === 0) stream.pendingAge = 0
    for (let i = 0; i < entries.length; i++) stream.pending.push(entries[i])
    if (!stream.paint) return
    if (split) root._pendingSplitListing = stream
    else root._pendingListing = stream
  }

  function _dropListingFlush(stream, split) {
    if (split && root._pendingSplitListing === stream) root._pendingSplitListing = null
    if (!split && root._pendingListing === stream) root._pendingListing = null
  }

  function _flushListing(stream, split) {
    root._dropListingFlush(stream, split)
    const batch = stream.pending
    stream.pending = []
    if (!stream.live() || batch.length === 0) return
    if (stream.paint) root._mergeListing(stream, batch, split)
    else stream.entries = batch
  }

  function _mergeListing(state, batch, split) {
    if (!Array.isArray(batch) || batch.length === 0) return
    const order = root._listingOrder(split)
    if (state.signature !== order.signature) {
      state.entries = FilePickerModel.sortRows(state.entries, order.key, order.descending, order.options)
      state.signature = order.signature
    }
    state.entries = FilePickerModel.mergeRows(state.entries, batch, order.key, order.descending, order.options)
    if (split) {
      root.splitBaseEntries = state.entries
      if (!root.splitSearchOpen || root.splitQueryMode === "filter") root._rebuildSplit(state, batch)
    } else {
      root.baseEntries = state.entries
      if (!root.searchOpen || root.queryMode === "filter") root._rebuild(state, batch)
    }
  }

  // A streamed merge keeps the old rows. Index just the newly visible
  // entries on this publication edge; all other writes use the normal edge.
  property var _streamRowsAdopting: null
  function _adoptRows(rows, batch, split) {
    if (batch !== undefined) {
      const searching = split ? root.splitSearchOpen : root.searchOpen
      const query = split ? root.splitSearchQuery : root.searchQuery
      const hidden = split ? root.splitShowHidden : root.prefs.showHidden === true
      const matching = searching ? root._filterRows(batch, query) : batch
      root._rememberRows(hidden ? matching : matching.filter(row => row.hidden !== true))
      root._streamRowsAdopting = rows
    }
    if (split) root.splitRows = rows
    else root.rows = rows
    root._streamRowsAdopting = null
  }

  function _clearListing() {
    if (root.baseEntries.length > root._tabListingBudget)
      FileManagerBackend.scheduleMemoryReclaim()
    root._clearTreeCache(false)
    root.baseEntries = []
    root.rows = []
    root.dirOwner = ""
    root.dirInGitRepo = false
    root.dirWritable = false
    root.dirWritableReason = ""
    root.freeBytes = -1
    root._page.adopt(null)
    root.loadError = ""
    root._syncRows()
  }

  // Filter is local by design: it never walks the filesystem, never starts an
  // IPC request per keystroke and never leaves the current directory's data.
  // Matching is on the entry's own name, so typing part of the folder path
  // does not turn every row into a hit.
  function _filterRows(entries, query) {
    const needle = String(query ?? "").trim().toLowerCase()
    if (needle === "") return entries
    return entries.filter(row =>
      String(row?.name ?? "").toLowerCase().indexOf(needle) >= 0)
  }

  function _traceListingFirstPage() {
    if (!root._listingTracePending) return
    if (root.loading && root.rows.length === 0) return
    root._listingTracePending = false
    if (root.loadError !== "") return
    VbHost.trace("listing-first-page")
  }

  function _rebuild(stream, batch) {
    const filtering = root.searchOpen && root.queryMode === "filter"
    const raw = root.searchOpen
      ? (filtering ? root._filterRows(root.baseEntries, root.searchQuery)
        : root.searchEntries)
      : root.baseEntries
    // A normal listing includes dotfiles. A search walks only the allowed
    // subtrees, so a hidden-file setting change restarts that walk.
    const source = root.prefs.showHidden === true
      ? raw : raw.filter(row => row.hidden !== true)
    const order = root._listingOrder(false)
    // A merged batch is already in this order; sorting it again on every
    // frame of a streamed search would only add latency to the first paint.
    const prepared = stream?.signature === order.signature
      ? source : FilePickerModel.sortRows(source, order.key, order.descending, order.options)
    root._adoptRows(prepared, batch, false)
    root._syncRows()
    root._clampScrollSoon()
    root._traceListingFirstPage()
  }

  function _stopScrollAnims(view) {
    mainWheelBoost.cancelScroll(view)
  }

  function _stopSplitScrollAnims(view) {
    splitWheelBoost.cancelScroll(view)
  }

  function _paneViews(split) {
    return [root._viewForMode("details", split), root._viewForMode("list", split),
      root._viewForMode("icons", split)]
  }

  function _clampScroll() {
    const views = root._paneViews(false)
    for (let i = 0; i < views.length; i++) {
      const view = views[i]
      if (!view) continue
      const minY = root._viewMinScroll(view)
      const maxY = root._viewMaxScroll(view)
      const maxX = Math.max(0, view.contentWidth - view.width)
      if (view.contentY > maxY || view.contentY < minY
          || view.contentX > maxX || view.contentX < 0)
        root._stopScrollAnims(view)
      if (view.contentY > maxY) view.contentY = maxY
      else if (view.contentY < minY) view.contentY = minY
      if (view.contentX > maxX) view.contentX = maxX
      else if (view.contentX < 0) view.contentX = 0
    }
  }

  function _clampScrollSoon() {
    Qt.callLater(root._clampScroll)
  }

  function _clampSplitScroll() {
    const views = root._splitScrollViews()
    for (let i = 0; i < views.length; i++) {
      const view = views[i]
      if (!view) continue
      const minY = root._viewMinScroll(view)
      const maxY = root._viewMaxScroll(view)
      const maxX = Math.max(0, view.contentWidth - view.width)
      if (view.contentY > maxY || view.contentY < minY
          || view.contentX > maxX || view.contentX < 0)
        root._stopSplitScrollAnims(view)
      if (view.contentY > maxY) view.contentY = maxY
      else if (view.contentY < minY) view.contentY = minY
      if (view.contentX > maxX) view.contentX = maxX
      else if (view.contentX < 0) view.contentX = 0
    }
  }

  function _clampSplitScrollSoon() {
    Qt.callLater(root._clampSplitScroll)
  }

  function _resetScroll() {
    const views = root._paneViews(false)
    for (let i = 0; i < views.length; i++) {
      const view = views[i]
      if (!view) continue
      root._stopScrollAnims(view)
      view.contentX = 0
      view.contentY = 0
    }
  }

  // Per-folder scroll memory. Leaving a folder records where the main or
  // split views were scrolled; Back, Forward, Up and opening the folder
  // again put them back on that spot once its rows have settled. Only
  // scrolled folders use space, and the oldest entries expire first.
  property var _scrollMemory: ({})
  property var _scrollOrder: []
  readonly property int _scrollMemoryLimit: 96
  property string _pendingMainScroll: ""
  property string _pendingSplitScroll: ""

  function _scrollKey(split, location) {
    return (split === true ? "split:" : "main:") + String(location ?? "")
  }

  function _paneScrollViews(split) {
    return split === true ? root._splitScrollViews()
      : [root._viewForMode("details", false), root._viewForMode("list", false),
        root._viewForMode("icons", false)]
  }

  function _rememberScroll(split, location) {
    const where = String(location ?? "")
    if (where === "") return
    if (split === true
        ? (root.splitLoading || root.splitError !== ""
          || (root.splitSearchOpen && root.splitQueryMode === "search"))
        : (root.loading || root.loadError !== ""
          || (root.searchOpen && root.queryMode === "search"))) return
    const key = root._scrollKey(split, where)
    const views = root._paneScrollViews(split)
    const saved = []
    let scrolled = false
    for (let i = 0; i < views.length; i++) {
      const view = views[i]
      if (view === null || view === undefined) {
        saved.push({ x: 0, y: 0 })
        continue
      }
      const x = Math.max(0, Number(view.contentX) || 0)
      const y = Math.max(0, (Number(view.contentY) || 0) - (Number(view.originY) || 0))
      saved.push({ x: x, y: y })
      if (x > 0.5 || y > 0.5) scrolled = true
    }
    const order = root._scrollOrder.filter(item => item !== key)
    const memory = Object.assign({}, root._scrollMemory)
    if (!scrolled) {
      if (memory[key] !== undefined) {
        delete memory[key]
        root._scrollMemory = memory
        root._scrollOrder = order
      }
      return
    }
    memory[key] = saved
    order.push(key)
    while (order.length > root._scrollMemoryLimit) delete memory[order.shift()]
    root._scrollMemory = memory
    root._scrollOrder = order
  }

  function _restoreScroll(split, location) {
    const where = String(location ?? "")
    if (where === "") return false
    const key = root._scrollKey(split, where)
    const saved = root._scrollMemory[key]
    if (saved === undefined) return false
    const views = root._paneScrollViews(split)
    for (let i = 0; i < views.length; i++) {
      const view = views[i]
      const entry = saved[i]
      if (view === null || view === undefined || entry === undefined) continue
      view.forceLayout()
      view.contentX = entry.x
      view.contentY = root._viewMinScroll(view) + entry.y
    }
    if (split === true) root._clampSplitScroll()
    else root._clampScroll()
    const order = root._scrollOrder.filter(item => item !== key)
    order.push(key)
    root._scrollOrder = order
    return true
  }

  // The two views live inside the window tree; these aliases let model
  // updates clamp their offsets without reaching through the whole graph.
  property var listViewRef: null
  property var gridViewRef: null
  property var compactListViewRef: null
  property var splitCompactListViewRef: null
  property var groupedGridViewRef: null
  property var groupedCompactListViewRef: null
  property var splitGroupedGridViewRef: null
  property var splitGroupedCompactListViewRef: null
  // A promoted split pane restores its scroll offset on the first main pane
  // row set after the handoff; there is no timer and no guessed delay.
  property real _pendingMainScrollY: -1

  function _applyPendingMainScroll() {
    if (root._pendingMainScrollY < 0) return
    const view = root._viewForMode(root.mainViewMode, false)
    if (!view) return
    const y = root._pendingMainScrollY
    root._pendingMainScrollY = -1
    view.contentY = Math.max(root._viewMinScroll(view),
      Math.min(y, root._viewMaxScroll(view)))
  }

  // Retire identities when their source changes. Filtering and sorting
  // only change the projection, so they do not rebuild the retention maps.
  onLoadingChanged: if (!root.loading) Qt.callLater(root._pruneKnownPaths)
  onSplitLoadingChanged: if (!root.splitLoading) Qt.callLater(root._pruneKnownPaths)
  onBaseEntriesChanged: if (!root.loading) Qt.callLater(root._pruneKnownPaths)
  onSplitBaseEntriesChanged: if (!root.splitLoading) Qt.callLater(root._pruneKnownPaths)
  onSearchEntriesChanged: if (!root.searching) Qt.callLater(root._pruneKnownPaths)
  onSplitSearchEntriesChanged: if (!root.splitSearching) Qt.callLater(root._pruneKnownPaths)
  onSearchingChanged: if (!root.searching) Qt.callLater(root._pruneKnownPaths)
  onSplitSearchingChanged: if (!root.splitSearching) Qt.callLater(root._pruneKnownPaths)
  onRowsChanged: {
    if (root.rows !== root._streamRowsAdopting) root._rememberRows(root.rows)
    root._applyPendingMainScroll()
  }
  onSplitRowsChanged: {
    if (root.splitRows !== root._streamRowsAdopting) root._rememberRows(root.splitRows)
  }

  function _groupedChunkForDisplay(displayIndex, split) {
    const chunks = split ? root._splitChunks : root._mainChunks
    for (let i = 0; i < chunks.length; i++) {
      const chunk = chunks[i]
      if (chunk.chunkCount > 0 && displayIndex >= chunk.firstDisplayIndex
          && displayIndex < chunk.firstDisplayIndex + chunk.chunkCount) return i
    }
    return -1
  }

  function _groupedReveal(displayIndex, split, center) {
    if (displayIndex < 0) return
    const mode = split ? root.splitViewMode : root.mainViewMode
    const view = root._viewForMode(mode, split)
    const chunkIndex = root._groupedChunkForDisplay(displayIndex, split)
    if (!view || chunkIndex < 0) return
    view.positionViewAtIndex(chunkIndex, center === true ? ListView.Center : ListView.Contain)
    const item = view.itemAtIndex(chunkIndex)
    const chunk = (split ? root._splitChunks : root._mainChunks)[chunkIndex]
    if (!item || !chunk) return
    const local = displayIndex - chunk.firstDisplayIndex
    const headerH = chunk.showHeader
      ? (split ? root.splitGroupHeaderHeight : root.groupHeaderHeight) : 0
    let offsetY = headerH
    let cellH = split ? root.splitRowHeight : root.rowHeight
    if (mode === "icons") {
      const cellW = split ? root.splitCellWidth : root.cellWidth
      const cols = Math.max(1, Math.floor(item.width / cellW))
      offsetY += Math.floor(local / cols) * (split ? root.splitCellHeight : root.cellHeight)
      cellH = split ? root.splitCellHeight : root.cellHeight
    } else {
      const colW = split ? root.splitListColumnWidth : root.listColumnWidth
      const cols = Math.max(1, Math.floor(item.width / colW))
      const rows = FileListLayout.balancedRowsPerCol(chunk.chunkCount, cols)
      offsetY += (local % rows) * cellH
    }
    const top = item.y + offsetY
    if (top < view.contentY || top + cellH > view.contentY + view.height) {
      view.contentY = Math.max(root._viewMinScroll(view), Math.min(
        root._viewMaxScroll(view), top - Math.max(0, (view.height - cellH) / 3)))
    }
  }

  function _reveal(index) {
    const displayIndex = root._displayRowIndex(index, false)
    if (displayIndex < 0) return
    if (root._paneGroupedGrid(false)) {
      root._groupedReveal(displayIndex, false, false)
    } else if (root.mainViewMode === "icons")
      gridView.positionViewAtIndex(displayIndex, GridView.Contain)
    else if (root.listActive)
      compactList.positionViewAtIndex(displayIndex, GridView.Contain)
    else
      listView.positionViewAtIndex(displayIndex, ListView.Contain)
  }

  // ---------------------------------------------------------------- requests

  function _loadPlaces(pollOnly) {
    if (root._placesPending) {
      if (pollOnly !== true) root._placesAgain = true
      return
    }
    root._placesPending = true
    function finished() {
      root._placesPending = false
      if (root._placesAgain) {
        root._placesAgain = false
        Qt.callLater(root._loadPlaces)
      }
    }
    root._request("places", {}, result => {
      root._placesLoaded = true
      root.controller.app.rememberInventory(result)
      finished()
    }, error => {
      finished()
      root._showNotice(error.message ?? "Could not read places", true)
    })
  }

  function _loadInitialPlaces() {
    // The local view can render while GIO activates the volume monitors.
    if (root.networkLoaded !== true && !root._networksPending) root._loadNetworks()
    if (!root._placesLoaded && !root._placesPending) root._loadPlaces()
  }

  function _deviceLabel(device) {
    if (device?.portable === true) return String(device.label ?? "")
    const label = String(device?.label ?? "")
    const name = String(device?.name ?? "")
    const fs = String(device?.fstype ?? "")
    const size = Number(device?.sizeBytes) > 0 ? FilePickerModel.formatSize(Number(device.sizeBytes)) : ""
    if (device?.mounted === false && name !== "" && label === name && fs !== "")
      return [size, fs, "volume"].filter(part => part !== "").join(" ")
    return label !== "" ? label : name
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
    const path = String(device.path ?? "")
    if (path !== "") root._openLocation(path, true)
  }

  // Sidebar locations follow the focused pane. The split cannot show Trash,
  // so that one location still opens in the main pane.
  function _openLocation(path, remember) {
    const raw = String(path ?? "")
    if (raw === "trash:") {
      root._openTrash(remember)
      return
    }
    if (root.splitFocused) {
      const clean = Listing.normalizeLocation(raw, Paths.home)
      if (clean === "" || clean === "trash:") return
      root.activePane = "split"
      root._loadSplitDir(clean, remember !== false)
      return
    }
    root._navigate(raw, remember)
  }

  function _openDeviceInNewTab(device) {
    if (!device) return
    if (root._devicePortable(device)) {
      root._openInNewTab(String(device.uri ?? ""), false)
      return
    }
    if (device.mounted === false) return
    const path = String(device.path ?? device.mountPath ?? "")
    if (path !== "") root._openInNewTab(path, false)
  }

  function _networkUriKey(uri) {
    return NetworkDrives.uriKey(uri)
  }

  function _networkUsername(uri) {
    return NetworkDrives.usernameFromUri(uri)
  }

  function _savedNetwork(uri) {
    const key = root._networkUriKey(uri)
    const saved = Array.isArray(root.prefs.networks) ? root.prefs.networks : []
    for (let i = 0; i < saved.length; i++) {
      if (root._networkUriKey(saved[i].uri) === key) return saved[i]
    }
    return null
  }

  function _loadNetworks(pollOnly) {
    if (root._networksPending) {
      if (pollOnly !== true) root._networksAgain = true
      return
    }
    root._networksPending = true
    function finished() {
      root._networksPending = false
      // A mount that just appeared needs its capacity meter without waiting
      // for the next unrelated reload; the helper only queries a changed set.
      root._refreshNetworkUsage()
      if (root._networksAgain) {
        root._networksAgain = false
        Qt.callLater(root._loadNetworks)
      }
    }
    root._request("networks", {}, result => {
      root.networkAvailable = result.available === true
      root.networkConnected = Array.isArray(result.connected) ? result.connected : []
      root.networkDiscovered = Array.isArray(result.discovered) ? result.discovered : []
      root.networkSchemes = Array.isArray(result.schemes) ? result.schemes : []
      root.networkLoaded = true
      finished()
    }, error => {
      root.networkAvailable = false
      root.networkConnected = []
      root.networkDiscovered = []
      root.networkSchemes = []
      root.networkLoaded = true
      finished()
    })
  }

  function _openNetworkDialog(mode, row, pane) {
    const item = typeof row === "string" ? { uri: row } : (row ?? {})
    root._beginDialog("network")
    root._closeMenus()
    root.networkDialogMode = mode === "edit" || mode === "auth" ? mode : "add"
    root.networkDialogError = ""
    root._networkExampleIndex = 0
    root.networkDraftId = mode === "auth" ? "" : String(item.id ?? "")
    root.networkDraftLabel = mode === "auth" ? "" : String(item.label ?? "")
    root.networkDraftUri = String(item.uri ?? "")
    root.networkDraftUsername = String(item.username ?? "") !== ""
      ? String(item.username) : root._networkUsername(item.uri)
    root.networkDraftPassword = ""
    root._networkAuthPane = pane === "split" ? "split" : "main"
    root.networkDialogOpen = true
    Qt.callLater(function() {
      if (root.networkDialogMode === "auth") networkPasswordField.grabFocus()
      else networkUriField.grabFocus()
    })
  }

  function _closeNetworkDialog() {
    root.networkDialogOpen = false
    root.networkDialogError = ""
    root.networkDraftPassword = ""
  }

  function _connectNetwork(uri, username, password, pane) {
    if (pane === "split") {
      root._loadSplitDir(uri, true, undefined, false, password, username)
      return
    }
    root._openPath(uri, password, username)
  }

  function _submitNetworkDialog() {
    const uri = String(root.networkDraftUri ?? "").trim()
    const username = String(root.networkDraftUsername ?? "").trim()
    const password = String(root.networkDraftPassword ?? "")
    if (!root._isRemoteUri(uri)) {
      root.networkDialogError = "Enter a network address such as "
        + NetworkProtocols.exampleAt(root._networkExampleIndex)
      return
    }
    // The field's live validator and this submit path agree on the installed
    // GVfs protocol table; a red address cannot be saved by pressing Return.
    if (root._networkAddressInvalid(uri)) {
      root.networkDialogError = "This protocol is not available. Supported addresses "
        + "include " + NetworkProtocols.exampleAt(0)
      return
    }
    const mode = root.networkDialogMode
    const pane = root._networkAuthPane
    if (mode === "add" || mode === "edit") {
      const key = root._networkUriKey(uri)
      const saved = Array.isArray(root.prefs.networks) ? root.prefs.networks.slice() : []
      const entry = {
        id: root.networkDraftId !== "" ? root.networkDraftId : key,
        label: String(root.networkDraftLabel ?? "").trim() !== ""
          ? String(root.networkDraftLabel).trim() : root._locationName(uri),
        uri: uri,
        username: username
      }
      root.controller.app.setPref("networks", NetworkDrives.upsertDrive(saved, entry))
      const connect = mode === "add"
      root._closeNetworkDialog()
      if (connect) root._connectNetwork(uri, username, password, pane)
      return
    }
    root._closeNetworkDialog()
    root._connectNetwork(uri, username, password, pane)
  }

  function _promptRemoteAuth(path, pane, username, message) {
    root._openNetworkDialog("auth", {
      uri: path,
      username: String(username ?? "") !== "" ? String(username)
        : root._networkUsername(path)
    }, pane)
    root.networkDialogError = String(message ?? "Authentication is required for this network location")
  }

  function _pinNetwork(row) {
    if (!row || !root._isRemoteUri(row.uri)) return
    const key = root._networkUriKey(row.uri)
    const saved = NetworkDrives.upsertDrive(
      Array.isArray(root.prefs.networks) ? root.prefs.networks : [],
      NetworkDrives.pinEntry(row, function(uri) { return root._locationName(uri) }))
    root.controller.app.setPref("networks", saved)
    root._showNotice("Pinned " + String(row.label ?? root._locationName(row.uri)))
  }

  function _unpinNetwork(row) {
    if (!row) return
    const key = root._networkUriKey(row.uri)
    const saved = Array.isArray(root.prefs.networks) ? root.prefs.networks : []
    const next = NetworkDrives.removeDrive(saved, row.uri)
    if (next.length === saved.length) return
    root.controller.app.setPref("networks", next)
    root._showNotice("Removed " + String(row.label ?? root._locationName(row.uri)))
  }

  function _activateNetwork(row) {
    if (!row || !root.networkAvailable) return
    const uri = String(row.uri ?? "")
    if (!root._isRemoteUri(uri)) return
    root._closeMenus()
    if (root.splitFocused) {
      root.activePane = "split"
      if (root._networkUriKey(root.splitDir) !== root._networkUriKey(uri))
        root._loadSplitDir(uri, true, undefined, false, "", String(row.username ?? ""))
      return
    }
    if (root._networkUriKey(root.dir) !== root._networkUriKey(uri))
      root._openPath(uri, "", String(row.username ?? ""))
  }

  function _openNetworkAdd() {
    if (!root.networkAvailable) return
    root._openNetworkDialog("add", null, root.splitFocused ? "split" : "main")
  }

  function _networkAuthority(uri) {
    const text = String(uri ?? "")
    const schemeAt = text.indexOf("://")
    if (schemeAt < 0) return ""
    return text.slice(schemeAt + 3).split(/[/?#]/)[0]
  }

  function _networkHost(uri) {
    const authority = root._networkAuthority(uri)
    return authority.slice(authority.lastIndexOf("@") + 1)
  }

  function _networkScheme(uri) {
    return NetworkDrives.schemeOf(uri)
  }

  // The address field accepts a password in the userinfo slot, but Properties
  // is a read-back view and must never turn that into visible text.
  function _networkDisplayAddress(uri) {
    const text = String(uri ?? "")
    const schemeAt = text.indexOf("://")
    if (schemeAt < 0) return text
    const authority = root._networkAuthority(text)
    const at = authority.lastIndexOf("@")
    if (at < 0) return text
    const user = authority.slice(0, at).split(":")[0]
    const tail = text.slice(schemeAt + 3 + authority.length)
    return text.slice(0, schemeAt + 3) + (user !== "" ? user + "@" : "")
      + authority.slice(at + 1) + tail
  }

  // The Open in group a mounted sidebar entry offers is the regular
  // directory row's group, payloads and conditions included: New Tab,
  // Split View (while split is closed) and, for a local folder, Terminal.
  // The menu target carries a synthetic directory row at the mount so
  // those existing payloads navigate exactly as they do for a listed
  // folder, accessibility and terminal checks included. A network mount
  // has no local terminal, matching the remote row menu.
  function _mountedOpenInEntry(location, local) {
    const actions = [
      { label: "Open in New Tab", icon: "file-folder", payload: "openNewTab" },
      { label: "Open in Split View", icon: "split-mode",
        payload: "openSplit", enabled: !root.splitOpen }
    ]
    if (local && !root.rootBrowseActive)
      actions.push({ label: "Open in Terminal", icon: "tui", payload: "terminal" })
    return root._openInEntry(actions)
  }

  function _mountedRow(location) {
    return { path: String(location), isDir: true, readable: true,
      executable: true, uid: -1 }
  }

  function _openNetworkMenu(row, point) {
    if (!row) return
    const entries = [{
      label: row.mounted === true ? "Open" : "Connect",
      icon: "file-network", payload: "networkOpen"
    }]
    if (row.mounted === true && String(row.uri ?? "") !== "")
      entries.push(root._mountedOpenInEntry(String(row.uri), false))
    entries.push({ separator: true })
    entries.push({ label: "Edit", icon: "pencil", payload: "networkEdit" })
    if (row.mounted === true)
      entries.push({ label: "Disconnect", icon: "link-off", payload: "networkDisconnect" })
    if (row.pinned === true) {
      entries.push({ label: "Unpin", icon: "pin", payload: "networkUnpin" })
    } else {
      entries.push({ label: "Pin to sidebar", icon: "pin", payload: "networkPin" })
    }
    entries.push({ separator: true })
    entries.push({ label: "Copy Address", icon: "link", payload: "networkCopyAddress" })
    entries.push({ label: "Properties", icon: "info", payload: "networkProperties" })
    root._menuTarget = row.mounted === true && String(row.uri ?? "") !== ""
      ? { kind: "rows", row: root._mountedRow(row.uri), network: row }
      : { kind: "network", network: row }
    root._menuEntries = entries
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  function _disconnectNetwork(row) {
    if (!row || row.mounted !== true || !root._isRemoteUri(row.uri)) return
    if (FileManagerBackend.busy) {
      root._showNotice("Wait for the current operation to finish")
      return
    }
    if (root._networkBusyKey !== "") return
    const key = root._networkUriKey(row.uri)
    const inside = (root._networkUriKey(root.dir) === key
      || root._networkUriKey(root.dir).startsWith(key + "/"))
    const insideSplit = root.splitOpen
      && (root._networkUriKey(root.splitDir) === key
        || root._networkUriKey(root.splitDir).startsWith(key + "/"))
    root._networkBusyKey = key
    root._mutate("unmount", {
      device: String(row.uri), gvfs: true
    }, result => {
      root._networkBusyKey = ""
      root._loadNetworks()
      root._loadPlaces()
      if (inside) root._navigate(Paths.home, true)
      if (insideSplit) root._loadSplitDir(Paths.home, true)
      root._showNotice("Disconnected " + String(row.label ?? root._locationName(row.uri)))
    }, error => {
      root._networkBusyKey = ""
      root._showNotice(error.message ?? "Could not disconnect this network drive", true)
    })
  }

  function _showNetworkProperties(row) {
    if (!row) return
    const uri = String(row.uri ?? "")
    const scheme = String(row.scheme ?? "") !== ""
      ? String(row.scheme).toLowerCase() : root._networkScheme(uri)
    const host = root._networkHost(uri)
    const username = String(row.username ?? "") !== ""
      ? String(row.username) : root._networkUsername(uri)
    const lines = [
      { label: "Type", value: "Network location" },
      { label: "Protocol", value: scheme !== "" ? scheme.toUpperCase() : "Unknown" },
      { label: "Host", value: host !== "" ? host : "Unknown" },
      { label: "Address", value: root._networkDisplayAddress(uri) },
      { label: "Username", value: username !== "" ? username : "Not set" },
      { label: "Status", value: row.mounted === true ? "Connected" : "Not connected" },
      { label: "Sidebar", value: row.pinned === true ? "Pinned" : "Not pinned" }
    ]
    if (String(row.mountPath ?? "") !== "")
      lines.push({ label: "Mount point", value: String(row.mountPath) })
    root.prompt = {
      kind: "networkProperties",
      title: "Properties",
      message: String(row.label ?? root._locationName(uri)),
      input: false,
      lines: lines,
      accept: "Close"
    }
    root.promptOpen = true
  }

  function _promptUnlock(device) {
    if (!device || device.locked !== true) return
    if (root.operationBusy) {
      root._showNotice("Wait for the current operation to finish")
      return
    }
    const label = String(device.label ?? device.device ?? "disk")
    root._unlockDevice = device
    root.prompt = {
      kind: "unlock",
      title: "Unlock " + label,
      message: "Enter the passphrase for this encrypted volume.",
      input: true,
      sensitive: true,
      placeholder: "Passphrase",
      accept: "Unlock"
    }
    root.promptValue = ""
    root.promptOpen = true
    Qt.callLater(function() { promptField.grabFocus() })
  }

  function _deviceKey(device) {
    return String(device?.device ?? device?.path ?? "")
  }

  // Hidden devices are remembered across boots, so they need an identity that
  // survives /dev/sdX renaming and the different row QStorageInfo builds after
  // a mount. The backend publishes a UUID/part-UUID-backed id for block
  // devices and the URI for GVfs devices; the old path remains an alias so
  // preferences written by earlier builds keep working.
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
    root.controller.app.setPref("deviceOrder", next)
  }

  function _deviceHidden(device) {
    const aliases = root._deviceAliases(device)
    for (let i = 0; i < aliases.length; i++) {
      if (root.hiddenDeviceKeys.indexOf(aliases[i]) >= 0) return true
    }
    return false
  }

  // Hiding and revealing rows is a layout change, not a filter refresh:
  // collapse the rows first, then commit the preference, so the section below
  // slides instead of jumping. The reverse reveals rows from zero height.
  function _setShowHiddenDrives(value) {
    const shown = value === true
    root.showHiddenDevices = shown
    root.controller.app.setPref("showHiddenDevices", shown)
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
    // Keep the preference array stable when the device was already in the
    // requested state, while still migrating legacy path keys on the way.
    if (next.length === before.length && next.every((key, i) => key === before[i]))
      return
    root.controller.app.setPref("hiddenDevices", next)
  }

  function _openDeviceHeaderMenu(point) {
    root._menuTarget = { kind: "devicesHeader" }
    root._menuEntries = [
      { label: root.showHiddenDevices ? "Hide hidden disks" : "Show hidden disks",
        icon: root.showHiddenDevices ? "eye-closed" : "eye",
        indicator: "check", checked: root.showHiddenDevices === true,
        payload: "showHiddenDevices", enabled: root.hiddenDeviceCount > 0 },
      { separator: true },
      { label: "Refresh disks", icon: "rotate-cw", payload: "refreshDevices" }
    ]
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  function _unlockVolume(device, secret) {
    if (!device || secret === "") return
    const key = root._deviceKey(device)
    root._deviceBusyKey = key
    root._mutate("unlock", {
      device: String(device.device ?? ""),
      secret: secret
        }, result => {
      const path = String(result.path ?? result.mountPath ?? "")
      root._recentMountDevice = String(device.device ?? "")
      recentMountTimer.restart()
      root._deviceBusyKey = ""
      root._loadPlaces()
      if (path !== "") root._openLocation(path, true)
    }, error => {
      root._deviceBusyKey = ""
      root._showNotice(error.message ?? "Could not unlock the volume", true)
    })
  }

  function _mountDevice(device) {
    if (!device || device.mounted !== false) return
    if (device.locked === true) {
      root._promptUnlock(device)
      return
    }
    if (root.operationBusy) {
      root._showNotice("Wait for the current operation to finish")
      return
    }
    if (root._deviceBusyKey !== "") return
    root._deviceBusyKey = root._deviceKey(device)
    root._mutate("mount", {
      device: String(device.device ?? ""),
      gvfs: device.gvfs === true
    }, result => {
      // Opening the fresh mount is part of mounting, not a second user
      // action: the device row click, the menu item and the unlock flow all
      // land here or in _unlockVolume.
      const path = String(result.path ?? result.mountPath ?? "")
      root._recentMountDevice = String(device.device ?? "")
      recentMountTimer.restart()
      root._deviceBusyKey = ""
      root._loadPlaces()
      if (path !== "") root._openLocation(path, true)
    }, error => {
      root._deviceBusyKey = ""
      root._showNotice(error.message ?? "Could not mount the volume", true)
    })
  }

  function _unmountDevice(device) {
    if (!device || device.mounted === false || device.system === true) return
    if (FileManagerBackend.busy) {
      root._showNotice("Wait for the current operation to finish")
      return
    }
    if (root._deviceBusyKey !== "") return
    const mountPath = String(device.path ?? "")
    const inside = mountPath !== ""
      && (root.dir === mountPath || root.dir.startsWith(mountPath + "/"))
    const insideSplit = mountPath !== "" && root.splitOpen && root.splitDir !== ""
      && (root.splitDir === mountPath || root.splitDir.startsWith(mountPath + "/"))
    root._deviceBusyKey = root._deviceKey(device)
    root._mutate("unmount", {
      device: String(device.device ?? ""),
      gvfs: device.gvfs === true
    }, result => {
      root._deviceBusyKey = ""
      root._loadPlaces()
      if (inside) root._navigate(Paths.home, true)
      if (insideSplit) root._loadSplitDir(Paths.home, true)
    }, error => {
      root._deviceBusyKey = ""
      root._showNotice(error.message ?? "Could not unmount the volume", true)
    })
  }

  function _canSetMountPoint(device) {
    return device && device.system !== true && device.locked !== true
      && String(device.device ?? "").startsWith("/dev/")
      && String(device.fstype ?? "") !== ""
  }

  function _openMountPoint(device) {
    if (!root._canSetMountPoint(device) || root._mountPointRequest !== 0) return
    let failed = false
    root._mountPointRequest = root._mutate("setMountPoint", {
      operation: "inspect",
      device: String(device.device ?? ""),
      target: String(device.path ?? "")
    }, result => {
      root._mountPointRequest = 0
      if (result.ok !== true) {
        root._showNotice(String(result.message ?? "Could not load the mount settings."), true)
        return
      }
      if (root._canSetMountPoint(device) && root._mountPointRequest === 0)
        mountPointDialog.open(device, result)
    }, error => {
      failed = true
      root._mountPointRequest = 0
      const message = String(error.message ?? "Could not load the mount settings.")
      root._showNotice(message, error.code !== "cancelled")
    })
    if (root._mountPointRequest === 0 && !failed)
      root._showNotice("Could not load the mount settings.", true)
  }

  function _cancelMountPoint() {
    const id = root._mountPointRequest
    if (id > 0 && !FileManagerBackend.withdraw(id))
      root._request("cancel", { target: id })
  }

  function _runMountPoint(request, fromDialog) {
    const fail = error => {
      root._mountPointRequest = 0
      if (error.saved === true) root._loadPlaces()
      const message = (error.saved === true ? "Mount point saved. " : "")
        + String(error.message ?? "Could not set the mount point.")
      if (fromDialog && mountPointDialog.opened) {
        const closeOnCancel = mountPointDialog.cancelling && error.code === "cancelled"
        mountPointDialog.settle(message)
        if (closeOnCancel) {
          mountPointDialog.close()
          if (error.saved === true && root.window?.visible) root._showNotice(message, true)
        }
      } else if (root.window?.visible) {
        root._showNotice(message, error.code !== "cancelled")
      }
    }

    let failed = false
    root._mountPointRequest = root._mutate("setMountPoint", request, result => {
      root._mountPointRequest = 0
      if (result.ok !== true) {
        fail(result)
        return
      }

      root._loadPlaces()
      const dialogWasOpen = fromDialog && mountPointDialog.opened
      if (fromDialog) {
        mountPointDialog.settle("")
        mountPointDialog.close()
      }
      if (!root.window?.visible) return

      const destination = String(result.target ?? request.target)
      const oldPath = String(result.oldPath ?? request.oldPath ?? "")
      if (result.outcome === "confirmMove" && dialogWasOpen && oldPath !== ""
          && oldPath !== destination) {
        root.prompt = {
          kind: "moveMountPoint",
          title: "Move mount?",
          message: "The mount point was saved. Move the mounted disk from "
            + oldPath + " to " + destination + " now?",
          accept: "Move mount",
          cancel: "Keep current mount",
          mountArgs: Object.assign({}, request, { operation: "move", target: destination, oldPath: oldPath })
        }
        root.promptOpen = true
        return
      }

      if (request.operation === "move" && result.outcome === "mounted" && oldPath !== "") {
        const inside = path => path === oldPath || path.startsWith(oldPath + "/")
        if (inside(root.dir)) root._navigate(destination + root.dir.slice(oldPath.length), true)
        if (root.splitOpen && inside(root.splitDir))
          root._loadSplitDir(destination + root.splitDir.slice(oldPath.length), true)
      }
      root._showNotice(result.outcome === "mounted"
        ? "Disk mounted at " + destination : "Mount point saved")
    }, error => {
      failed = true
      fail(error)
    })
    if (root._mountPointRequest === 0 && !failed)
      fail({ message: "Could not start mount point setup." })
  }

  // Root browsing rides GVfs's admin backend. The backend keeps the mount in
  // its own process and browses it through GIO, handing the window a private
  // virtual root; GVfs does not expose admin mounts through gvfsd-fuse. The
  // mount is shared, but each tab decides for itself whether it browses that
  // virtual root, so elevation never spreads to a sibling tab.
  function _browseAsRoot(targetPath, pane) {
    const split = pane === "split"
    const wanted = String(targetPath ?? (split ? root.splitDir : root.dir))
    if (!split && root.rootBrowseActive) {
      const rel = wanted.replace(root._rootBrowsePath, "")
      root._navigate(root._rootBrowsePath + (rel.startsWith("/") ? rel : "/" + rel), true)
      return
    }
    if (split && root.splitRootBrowseActive) {
      const rel = wanted.replace(root._splitRootBrowsePath, "")
      root._loadSplitDir(root._splitRootBrowsePath
        + (rel.startsWith("/") ? rel : "/" + rel), true)
      return
    }
    if (split ? root._splitRootBrowseBusy : root._rootBrowseBusy) return
    if (root.operationBusy) {
      root._showNotice("Wait for the current operation to finish")
      return
    }
    if (split) {
      root._splitRootBrowseTarget = wanted
      root._splitRootBrowseBusy = true
    } else {
      root._rootBrowseTarget = wanted
      root._rootBrowseBusy = true
    }
    const finishBusy = () => {
      if (split) root._splitRootBrowseBusy = false
      else root._rootBrowseBusy = false
    }
    root._mutate("mount", { device: "admin:///", gvfs: true }, result => {
      finishBusy()
      const base = String(result.path ?? "")
      if (base === "") {
        root._showNotice("Root browsing needs GVfs admin support", true)
        return
      }
      const target = String(split ? root._splitRootBrowseTarget
        : root._rootBrowseTarget)
      const rel = target.startsWith("/") ? target : "/" + target
      if (split) {
        root._splitRootBrowsePath = base
        root._loadSplitDir(base + rel, true)
      } else {
        root._rootBrowsePath = base
        root._navigate(base + rel, true)
      }
    }, error => {
      finishBusy()
      root._showNotice(error.message ?? "Could not open root browsing", true)
    })
  }

  function _rootTabsRemain() {
    for (let i = 0; i < root.tabs.length; i++) {
      if (String(root.tabs[i]?.rootPath ?? "") !== "") return true
    }
    for (let i = 0; i < root.splitTabs.length; i++) {
      if (String(root.splitTabs[i]?.rootPath ?? "") !== "") return true
    }
    return false
  }

  // The admin mount is process-owned and shared by every root tab. Leave it
  // mounted until the last elevated tab is gone.
  function _releaseRootMountIfUnused() {
    if (root._rootTabsRemain()) return
    root._mutate("unmount", { device: "admin:///", gvfs: true }, null, null)
  }

  function _exitRootBrowse(pane) {
    const split = pane === "split"
    if (split) {
      if (!root.splitRootBrowseActive) return
      const base = root._splitRootBrowsePath
      const rel = root.splitDir.substring(base.length)
      const back = rel !== "" && rel.startsWith("/") ? rel : Paths.home
      const inRoot = path => path === base || path.startsWith(base + "/")
      root._splitBack = root._splitBack.filter(path => !inRoot(path))
      root._splitForward = root._splitForward.filter(path => !inRoot(path))
      root._splitRootBrowsePath = ""
      root._loadSplitDir(back, true)
      root._captureSplitTab()
    } else {
      if (!root.rootBrowseActive) return
      const rel = root.dir.substring(root._rootBrowsePath.length)
      const back = rel !== "" && rel.startsWith("/") ? rel : Paths.home
      const base = root._rootBrowsePath
      const inRoot = path => path === base || path.startsWith(base + "/")
      root._back = root._back.filter(path => !inRoot(path))
      root._forward = root._forward.filter(path => !inRoot(path))
      root._rootBrowsePath = ""
      root._navigate(back, true)
    }
    root._releaseRootMountIfUnused()
  }

  function _openDeviceMenu(device, point) {
    if (!device) return
    if (root._devicePortable(device)) {
      root._openNetworkMenu(device, point)
      return
    }
    const mounted = device.mounted !== false
    const hidden = root._deviceHidden(device)
    // A mounted disk's Open in group rides the regular directory-row
    // payloads through a synthetic row at its mount point, exactly like
    // a mounted network entry; device payloads keep target.device.
    root._menuTarget = mounted && String(device.path ?? "") !== ""
      ? { kind: "rows", row: root._mountedRow(device.path), device: device }
      : { kind: "device", device: device }
    const hideEntry = hidden
      ? { label: "Unhide", icon: "eye", payload: "deviceUnhide" }
      : { label: "Hide from sidebar", icon: "eye-closed", payload: "deviceHide" }
    // Root browsing mounts admin:///, which maps local paths only: a GVfs
    // device URI has no place under it, so those rows keep Open alone.
    const local = String(device.path ?? "").startsWith("/")
      && !root._isRemoteUri(String(device.path ?? ""))
    const mountPath = String(device.path ?? "")
    const entries = mounted
      ? [{ label: "Open", icon: "file-folder", payload: "deviceOpen" },
          ...(mountPath !== "" ? [root._mountedOpenInEntry(mountPath, local)] : []),
          ...(local ? [{ label: "Open as Root", icon: "lock",
            payload: "deviceRootBrowse" }] : []),
          { separator: true }]
      : [device.locked === true
          ? { label: "Unlock", icon: "lock", payload: "deviceUnlock" }
          : { label: "Mount", icon: "hard-drive", payload: "deviceMount" },
          { separator: true }]
    // The System row is the root filesystem, not a removable volume. It still
    // gets the normal row, usage bar and Open/Refresh/Hide actions, but an
    // Unmount entry here would only yield a confusing backend error.
    if (mounted && device.system !== true)
      entries.push({ label: "Unmount", icon: "hard-drive", payload: "deviceUnmount" })
    if (root._canSetMountPoint(device))
      entries.push({ label: "Set mount point", icon: "hard-drive", payload: "deviceSetMountPoint",
        enabled: root._mountPointRequest === 0 })
    entries.push({ label: "Properties", icon: "info", payload: "deviceProperties" })
    entries.push({ label: "Refresh disks", icon: "rotate-cw", payload: "refreshDrives" })
    // Removable media is transient, so it has no permanent sidebar slot to
    // hide; only fixed disks and the system row offer the hide entry.
    if (device.removable !== true) {
      entries.push({ separator: true })
      entries.push(hideEntry)
    }
    root._menuEntries = entries
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  // The startup path accepts the shorthand a person types in a shell: `~`
  // and `$HOME` expand to the home folder, and a relative path resolves
  // against it. The backend stat decides whether the result is a folder.
  function _startupPathValue() {
    let raw = String(root.prefs.startupPath ?? "").trim()
    if (root._isRemoteUri(raw)) return raw
    if (raw === "~" || raw === "$HOME") return Paths.home
    if (raw.startsWith("~/")) raw = Paths.home + raw.slice(1)
    else if (raw.startsWith("$HOME/")) raw = Paths.home + raw.slice(5)
    return FilePickerModel.normalizePath(raw, Paths.home)
  }

  // -------------------------------------------------------------- session

  property bool _restoringSession: false
  property bool _sessionRestored: false
  property bool _sessionSavePending: false
  property int _restoredTabSeq: 0

  // ShellState returns list-like wrappers for arrays; nothing here assumes a
  // JavaScript Array before it has gone through this reader.
  function _listOf(value) {
    const out = []
    if (value === null || value === undefined || typeof value !== "object") return out
    const count = Number(value.length)
    if (!Number.isFinite(count) || count < 0) return out
    for (let i = 0; i < count; i++) out.push(value[i])
    return out
  }

  function _idNumber(id) {
    const match = String(id ?? "").match(/(\d+)$/)
    return match ? Number(match[1]) : 0
  }

  // Only location and interaction state is persisted. A listing snapshot can
  // hold thousands of rows and is rebuilt by the backend on adoption.
  function _sessionTabs(raw, prefix) {
    const out = []
    const seen = {}
    for (const item of root._listOf(raw)) {
      if (item === null || typeof item !== "object") continue
      const trashOpen = item.trashOpen === true
      const dir = String(item.dir ?? "")
      if (dir === "" || dir === "trash:") continue
      if (!trashOpen && !dir.startsWith("/") && !root._isRemoteUri(dir)) continue
      let id = String(item.id ?? "")
      if (id === "" || seen[id] === true)
        id = prefix + "-restored-" + (++root._restoredTabSeq)
      if (id.indexOf(prefix + "-") !== 0) id = prefix + "-restored-" + (++root._restoredTabSeq)
      seen[id] = true
      out.push({
        id: id,
        dir: dir,
        trashOpen: trashOpen,
        rootPath: String(item.rootPath ?? ""),
        back: root._listOf(item.back).map(String),
        forward: root._listOf(item.forward).map(String),
        selectedPath: String(item.selectedPath ?? ""),
        selectedPaths: root._listOf(item.selectedPaths).map(String),
        selectedKeys: root._listOf(item.selectedKeys).map(String),
        selectedKey: String(item.selectedKey ?? ""),
        anchorIndex: Number(item.anchorIndex) || -1,
        anchorPath: String(item.anchorPath ?? ""),
        listing: null
      })
    }
    return out
  }

  function _tabLocationSnapshot() {
    return {
      dir: root.dir,
      trashOpen: root.trashOpen,
      rootPath: root.rootBrowseActive ? root._rootBrowsePath : "",
      back: root._back.slice(),
      forward: root._forward.slice(),
      selectedPath: root.selectedPath,
      selectedPaths: root.selectedPaths.slice(),
      selectedKeys: root.selectedKeys.slice(),
      selectedKey: root.selectedKey,
      anchorIndex: root.anchorIndex,
      anchorPath: root.anchorPath
    }
  }

  function sessionSnapshot() {
    const active = root._tabIndex(root.activeTabId)
    const tabs = root.tabs.map((tab, index) => index === active
      ? Object.assign({}, tab, root._tabLocationSnapshot()) : tab)
    return {
      tabs: tabs,
      activeTabId: root.activeTabId,
      splitTabs: root.splitTabs,
      activeSplitTabId: root.activeSplitTabId,
      splitOpen: root.splitOpen,
      splitDir: root.splitDir
    }
  }

  function persistSession() {
    if (root.prefs.restoreTabs !== true || root._restoringSession
        || root.tabs.length === 0) return
    root.controller.app.saveWindowSession(root._windowKey, root.sessionSnapshot())
  }

  function _scheduleSessionSave() {
    if (root._restoringSession || root._sessionSavePending) return
    root._sessionSavePending = true
    Qt.callLater(function() {
      root._sessionSavePending = false
      root.persistSession()
    })
  }

  // Reopen the previous session's tabs, in order, with the pane and split
  // state they were left in. A missing or unusable session falls back to the
  // remembered folder.
  function _restoreSession() {
    const session = root.controller.app.takeSession(root._windowKey)
    if (!session || typeof session !== "object") return false
    const tabs = root._sessionTabs(session.tabs, "tab")
    if (tabs.length === 0) return false
    root._restoringSession = true
    for (const tab of tabs)
      root._tabSeq = Math.max(root._tabSeq, root._idNumber(tab.id))
    root.tabs = tabs
    const requested = String(session.activeTabId ?? "")
    root.activeTabId = root._tabIndex(requested) >= 0 ? requested : String(tabs[0].id)
    root._applyTab(root.tabs[root._tabIndex(root.activeTabId)])
    const splitTabs = root._sessionTabs(session.splitTabs, "split-tab")
    root.splitTabs = splitTabs
    root.activeSplitTabId = ""
    if (splitTabs.length > 0) {
      for (const tab of splitTabs)
        root._splitTabSeq = Math.max(root._splitTabSeq, root._idNumber(tab.id))
      const requestedSplit = String(session.activeSplitTabId ?? "")
      root.activeSplitTabId = root._splitTabIndex(requestedSplit) >= 0
        ? requestedSplit : String(splitTabs[0].id)
      if (typeof session.splitOpen === "boolean")
        root.splitOpen = session.splitOpen
      if (root.splitOpen) {
        const tab = root.splitTabs[root._splitTabIndex(root.activeSplitTabId)]
        root._applySplitTab(tab)
        root.activePane = "split"
      }
    }
    root._restoringSession = false
    return true
  }

  // Session writes are coalesced: a tab activation touches several properties
  // in one turn, and only the settled state is worth storing.
  onTabsChanged: root._scheduleSessionSave()
  onActiveTabIdChanged: root._scheduleSessionSave()
  onSplitTabsChanged: root._scheduleSessionSave()
  onActiveSplitTabIdChanged: root._scheduleSessionSave()
  onDirChanged: {
    root._scheduleSessionSave()
    root._mainCollapsedGroups = ({})
    root._loadFolderView(false, true)
  }
  onSplitDirChanged: {
    root._scheduleSessionSave()
    root._splitCollapsedGroups = ({})
    root._loadFolderView(true, true)
  }

  function _replacePathProbe(remoteKey) {
    const previous = root._remotePathProbe
    root._remotePathProbe = remoteKey ?? ""
    if (previous !== "" && previous !== root._remotePathProbe)
      root._request("cancelRead", { replaceKey: previous })
    if (root._remotePathProbe !== "") Qt.callLater(root._loadInitialPlaces)
    return ++root._openPathGen
  }

  function _openStartupDir() {
    const mode = ["last", "home", "path"].includes(String(root.prefs.startupMode))
      ? String(root.prefs.startupMode) : "last"
    if (mode === "path") {
      const requested = String(root.prefs.startupPath ?? "").trim()
      const clean = root._startupPathValue()
      if (clean === "") {
        root._startupFallback("Startup folder not found")
        return
      }
      const generation = root._replacePathProbe(root._isRemoteUri(clean) ? "startup" : "")
      root._request("stat", { path: clean, countChildren: false,
        replaceKey: "startup" }, result => {
        if (generation !== root._openPathGen) return
        root._remotePathProbe = ""
        if (result.isDir === true) root._navigate(clean, false)
        else root._startupFallback(requested + " not found")
      }, error => {
        if (generation !== root._openPathGen) return
        root._remotePathProbe = ""
        if (root._isRemoteUri(clean) && error.code === "auth-required") {
          root._firstLoad = false
          root._promptRemoteAuth(clean)
          return
        }
        root._startupFallback(requested + " not found")
      })
      return
    }
    if (mode === "home") {
      root._navigate(Paths.home, false)
      return
    }
    // A session is the state of the previous launch: it only replaces an
    // empty window, and only once. A window already showing a folder (or a
    // later startup-mode change) keeps following the mode instead of
    // replaying tabs it did not open.
    if (root.prefs.restoreTabs === true && !root._sessionRestored
        && root.dir === "") {
      root._sessionRestored = true
      if (root._restoreSession()) return
    }
    const remembered = String(root.controller.app.lastDir ?? "")
    root._navigate(remembered !== "" ? remembered : Paths.home, false)
  }

  function _startupFallback(reason) {
    root._navigate(Paths.home, false)
    root._showNotice(reason, true)
  }

  // One popup card at a time. A dialog claims this before it opens; a second
  // card dismisses the first through the first's own close action, so its
  // cleanup, its focus return and its exit transition stay with its owner.
  // Subordinate surfaces - Diagnostics inside Settings, dropdowns, tooltips
  // and context menus - are part of their dialog and never claim it.
  property string _activeDialog: ""
  // The pane the open shred dialog was launched from, so its completion
  // clears the matching selection and reloads the matching view.
  property string _shredPane: "main"

  function _dismissDialog(kind) {
    switch (kind) {
    case "settings": root._closeSettings(); break
    case "network": root._closeNetworkDialog(); break
    case "bookmark": root._closeBookmarkEditor(); break
    case "prompt": root._dismissPrompt(); break
    case "archive": archiveDialog?.close(); break
    case "shred": shredDialog?.close(); break
    case "mountPoint": mountPointDialog?.close(true); break
    case "openWith": openWithPicker?.close(); break
    case "print": root.printDialog?.close(); break
    case "bulkRename": root.bulkRename?.close(); break
    }
  }

  function _beginDialog(kind) {
    const previous = root._activeDialog
    if (previous === kind) return
    root._activeDialog = kind
    if (previous !== "") root._dismissDialog(previous)
  }

  function _endDialog(kind) {
    if (root._activeDialog === kind) root._activeDialog = ""
  }

  function _openSettings() {
    if (root.settingsOpen) return
    root._beginDialog("settings")
    root._closeMenus()
    root._closePrompt()
    root.pathEditing = false
    root.settingsStartupPath = String(root.prefs.startupPath ?? "")
    root.settingsOpen = true
    root._readThumbnailCache()
    Qt.callLater(function() {
      if (root.settingsOpen) content.forceActiveFocus()
    })
  }

  // The remote-size field edits MiB while the preference stores bytes. One
  // commit path serves typing (Enter or leaving the field) and the wheel:
  // whole MiB, 0..100, and anything above the ceiling becomes the unlimited
  // 0. The facade applies exactly the same normalization to stale state.
  property bool _remoteMaxDirty: false

  function _commitRemoteMaxMiB() {
    const field = remoteMaxField
    if (!root._remoteMaxDirty) {
      field.releaseFocus()
      root._focusView()
      return
    }
    const text = String(field.input.text ?? "").trim()
    const typed = Number(text)
    let mib = Number.isFinite(typed) ? Math.floor(typed) : 0
    if (mib < 0 || mib > 100) mib = 0
    root._remoteMaxDirty = false
    root.controller.app.setPref("thumbnailRemoteMaxBytes", mib * 1024 * 1024)
    field.input.text = String(mib)
    field.releaseFocus()
    root._focusView()
  }

  function _stepRemoteMaxMiB(delta) {
    const current = Math.round(Number(root.prefs.thumbnailRemoteMaxBytes)
      / (1024 * 1024))
    let mib = Math.max(0, Math.min(100, current + Number(delta)))
    if (!Number.isFinite(mib)) mib = 0
    root._remoteMaxDirty = false
    root.controller.app.setPref("thumbnailRemoteMaxBytes", mib * 1024 * 1024)
    remoteMaxField.input.text = String(mib)
  }

  // Local sources have their own ceiling and their own commit path. The same
  // whole-MiB rule applies: 0..250, and anything above the ceiling becomes the
  // unlimited 0, matching the remote field and the facade's normalization.
  property bool _localMaxDirty: false

  function _commitLocalMaxMiB() {
    const field = localMaxField
    if (!root._localMaxDirty) {
      field.releaseFocus()
      root._focusView()
      return
    }
    const text = String(field.input.text ?? "").trim()
    const typed = Number(text)
    let mib = Number.isFinite(typed) ? Math.floor(typed) : 0
    if (mib < 0 || mib > 250) mib = 0
    root._localMaxDirty = false
    root.controller.app.setPref("thumbnailLocalMaxBytes", mib * 1024 * 1024)
    field.input.text = String(mib)
    field.releaseFocus()
    root._focusView()
  }

  function _stepLocalMaxMiB(delta) {
    const current = Math.round(Number(root.prefs.thumbnailLocalMaxBytes)
      / (1024 * 1024))
    let mib = Math.max(0, Math.min(250, current + Number(delta)))
    if (!Number.isFinite(mib)) mib = 0
    root._localMaxDirty = false
    root.controller.app.setPref("thumbnailLocalMaxBytes", mib * 1024 * 1024)
    localMaxField.input.text = String(mib)
  }

  function _readThumbnailCache() {
    if (root.thumbnailCacheBusy) return
    root._request("thumbnailCacheInfo", {}, result => {
      if (!root.thumbnailCacheBusy) root.thumbnailCacheBytes = Number(result.bytes)
    })
  }

  function _clearThumbnailCache() {
    if (root.thumbnailCacheBusy) return
    root.thumbnailCacheBusy = true
    root._request("clearThumbnailCache", {}, result => {
      root.thumbnailCacheBusy = false
      root.thumbnailCacheBytes = Number(result.bytes)
      FileManagerBackend.invalidateThumbnails()
    }, error => {
      root.thumbnailCacheBusy = false
      root._readThumbnailCache()
      root._showNotice(error.message ?? "Could not clear the thumbnail cache", true)
    })
  }

  function _closeSettings() {
    if (!root.settingsOpen) return
    if (emptyDoubleClickDropdown.open) emptyDoubleClickDropdown.close()
    root._abortStartupPicker()
    root._commitStartupPath()
    root.settingsOpen = false
    if (root.diagnosticsOpen) root._closeDiagnostics()
    root._focusView()
  }

  function _openDiagnostics() {
    if (root.diagnosticsOpen || root._diagnosticsPending) return
    root._closeMenus()
    root._closePrompt()
    root.pathEditing = false
    // The card's height follows its rows. Opening it first and filling the
    // rows later made the entrance transition play at the loading height and
    // then jump. Fetch first, then open with the final content in place; the
    // request is asynchronous, so nothing blocks. A second open uses the
    // already-read report.
    if (root.diagnosticsLoaded) {
      root.diagnosticsOpen = true
      Qt.callLater(function() {
        if (root.diagnosticsOpen) content.forceActiveFocus()
      })
      return
    }
    root._loadDiagnostics(true)
  }

  function _applyDiagnostics(result) {
    root.diagnosticsDaemons = Array.isArray(result.daemons) ? result.daemons : []
    root.diagnosticsGroups = Array.isArray(result.groups) ? result.groups : []
    root.diagnosticsSummary = result.summary && typeof result.summary === "object"
      ? result.summary : ({})
    root.diagnosticsRevision += 1
  }

  // One request path for the first open and Recheck. A refresh keeps the
  // previous report on screen until the new one replaces it, so the card
  // never collapses or reports a transient failure as a health state.
  function _loadDiagnostics(openWhenDone) {
    if (root.diagnosticsLoading) return
    root.diagnosticsLoading = true
    if (openWhenDone) root._diagnosticsPending = true
    root._request("diagnostics", {}, result => {
      root._diagnosticsPending = false
      root.diagnosticsLoading = false
      root._applyDiagnostics(result)
      root.diagnosticsLoaded = true
      if (!openWhenDone || !root.settingsOpen) return
      root.diagnosticsOpen = true
      Qt.callLater(function() {
        if (root.diagnosticsOpen) content.forceActiveFocus()
      })
    }, error => {
      root._diagnosticsPending = false
      root.diagnosticsLoading = false
      root._showNotice(error.message ?? (openWhenDone
        ? "Could not read diagnostics" : "Could not refresh diagnostics"), true)
    })
  }

  function _recheckDiagnostics() {
    if (root.diagnosticsLoading) return
    root._loadDiagnostics(false)
  }

  function _closeDiagnostics() {
    if (!root.diagnosticsOpen) return
    root.diagnosticsOpen = false
    root._focusView()
  }

  function _diagnosticColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "degraded") return Ui.solid("yellow")
    return Ui.solid("red")
  }

  function _diagnosticSummaryColor(state) {
    if (state === "healthy") return Ui.solid("green")
    if (state === "partial") return Ui.solid("yellow")
    if (state === "degraded") return Ui.solid("red")
    return Ui.tint("foreground_1", 0.5)
  }

  function _diagnosticSummaryLabel(state) {
    if (state === "healthy") return "Operational"
    if (state === "partial") return "Partially operational"
    if (state === "degraded") return "Degraded"
    return "Unknown"
  }

  function _diagnosticCountRows() {
    const counts = root.diagnosticsSummary.counts ?? ({})
    const rows = []
    const states = ["healthy", "degraded", "missing", "blocked"]
    for (let i = 0; i < states.length; i++) {
      const count = Number(counts[states[i]] ?? 0)
      if (count > 0) rows.push({ state: states[i], count: count })
    }
    return rows
  }

  function _diagnosticSegments() {
    const total = Number(root.diagnosticsSummary.total ?? 0)
    if (total <= 0) return []
    return root._diagnosticCountRows()
  }

  // The report is a plain-text rendering of the same backend contract the
  // card shows, including every message, detail, impact and resolution. It
  // never adds a fact the backend did not report.
  function _diagnosticsReport() {
    const summary = root.diagnosticsSummary
    const total = Number(summary.total ?? root.diagnosticsDaemons.length)
    const lines = ["Diagnostics", "",
      root._diagnosticSummaryLabel(String(summary.state ?? "")) + " · " + total + " checks"]
    const counts = root._diagnosticCountRows()
    if (counts.length > 0)
      lines.push(counts.map(row => row.count + " " + row.state).join("   "))

    const groups = root.diagnosticsGroups
    for (let g = 0; g < groups.length; g++) {
      const group = groups[g]
      lines.push("", String(group.title ?? "").toUpperCase())
      const checks = Array.isArray(group.checks) ? group.checks : []
      for (let c = 0; c < checks.length; c++) {
        const check = checks[c]
        const id = String(check.id ?? check.name ?? "")
        const version = String(check.version ?? "")
        const description = String(check.description ?? "")
        let head = id
        if (version !== "") head += " " + version
        if (description !== "") head += (version !== "" ? " · " : "  ") + description
        lines.push(head + " — " + String(check.state ?? ""))
        const message = String(check.message ?? "")
        if (message !== "") lines.push("  " + message)
        const details = Array.isArray(check.details) ? check.details : []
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

  function _copyDiagnosticsReport() {
    if (root.diagnosticsGroups.length === 0) return
    VbHost.setClipboardText(root._diagnosticsReport())
    root._showNotice("Diagnostics report copied")
  }

  function _commitStartupPath() {
    const value = String(root.settingsStartupPath ?? "").trim()
    if (value !== String(root.prefs.startupPath ?? ""))
      root.controller.app.setPref("startupPath", value)
  }

  function _setStartupMode(mode) {
    if (!["last", "home", "path"].includes(String(mode))) return
    root.controller.app.setPref("startupMode", String(mode))
    if (String(mode) === "path") Qt.callLater(function() {
      if (root.settingsOpen) startupPathField.grabFocus()
    })
  }

  function _startupPickerPath() {
    const value = String(root.settingsStartupPath ?? "").trim()
    if (value.startsWith("/")) return value
    if (value.startsWith("~")) return Paths.home + value.substring(1)
    return Paths.home
  }

  function _pickStartupFolder() {
    if (root._startupPickerId !== 0) {
      root._abortStartupPicker()
      return
    }
    const id = root.startupPicker.open({
      mode: "folder",
      title: "Choose startup folder",
      currentFolder: root._startupPickerPath()
    })
    if (id !== 0) root._startupPickerId = id
  }

  function _abortStartupPicker() {
    if (root._startupPickerId !== 0)
      root.startupPicker.cancel(root._startupPickerId)
    root._startupPickerId = 0
  }

  // ------------------------------------------------------------- split view

  property var _parkedSplitScroll: null

  function _splitScrollViews() {
    return [root._viewForMode("details", true), root._viewForMode("list", true),
      root._viewForMode("icons", true)]
  }

  function _evictParkedSplitListing() {
    if (root.splitOpen || root.splitReveal > 0.001
        || root.splitBaseEntries.length <= root._tabListingBudget) return
    const scroll = root._parkedSplitScroll
    if (scroll?.tab !== root.activeSplitTabId || scroll.dir !== root.splitDir) return
    root.splitBaseEntries = []
    root.splitRows = []
    root.splitViewModel.clear()
    root._splitViewModelRows = []
    FileManagerBackend.scheduleMemoryReclaim()
  }

  function _restoreParkedSplitScroll() {
    const scroll = root._parkedSplitScroll
    if (scroll === null || !root.splitOpen || root.splitLoading
        || root.splitReveal < 0.999) return
    root._parkedSplitScroll = null
    if (scroll.tab !== root.activeSplitTabId || scroll.dir !== root.splitDir) return
    const views = root._splitScrollViews()
    for (let i = 0; i < views.length; i++) {
      const view = views[i]
      view.forceLayout()
      view.contentX = scroll.views[i].x
      view.contentY = view.originY + scroll.views[i].y
    }
    root._clampSplitScroll()
  }

  function _rebuildSplit(stream, batch) {
    const filtering = root.splitSearchOpen && root.splitQueryMode === "filter"
    const source = root.splitSearchOpen
      ? (filtering ? root._filterRows(root.splitBaseEntries, root.splitSearchQuery)
        : root.splitSearchEntries)
      : root.splitBaseEntries
    const raw = Array.isArray(source) ? source : []
    const shown = root.splitShowHidden
      ? raw : raw.filter(row => row.hidden !== true)
    const order = root._listingOrder(true)
    root._renderedSplitOrder = order.signature + ":" + root.splitShowHidden
    const prepared = stream?.signature === order.signature
      ? shown : FilePickerModel.sortRows(shown, order.key, order.descending, order.options)
    root._adoptRows(prepared, batch, true)
    root._syncSplitRows()
    root._clampSplitScrollSoon()
  }

  function _refreshSplitOrder() {
    const signature = root._listingOrder(true).signature + ":" + root.splitShowHidden
    if (signature !== root._renderedSplitOrder) root._rebuildSplit()
  }

  function _splitTabIndex(id) {
    for (let i = 0; i < root.splitTabs.length; i++) {
      if (root.splitTabs[i].id === id) return i
    }
    return -1
  }

  function _splitListingSnapshot() {
    return {
      dir: root.splitDir,
      entries: root.splitBaseEntries,
      owner: root.splitDirOwner,
      inGitRepo: root.splitDirInGitRepo,
      writable: root.splitDirWritable,
      writableReason: root.splitDirWritableReason,
      freeBytes: root.splitFreeBytes
    }
  }

  function _applySplitListing(listing) {
    root._splitPage.adopt(null)
    root.splitBaseEntries = Array.isArray(listing.entries) ? listing.entries : []
    root.splitDirOwner = String(listing.owner ?? "")
    root.splitDirInGitRepo = listing.inGitRepo === true
    root.splitDirWritable = listing.writable === true
    root.splitDirWritableReason = String(listing.writableReason ?? "")
    root.splitFreeBytes = Number(listing.freeBytes ?? -1)
    root.splitLoading = false
    root.splitError = ""
  }

  function _ensureSplitTab(path) {
    if (root.splitTabs.length > 0) return
    const clean = FilePickerModel.normalizePath(String(path ?? ""), Paths.home)
    if (clean === "" || clean === "trash:") return
    const tab = {
      id: "split-tab-" + (++root._splitTabSeq),
      dir: root._splitRootBrowsePath === "" ? root._unrootedLocation(clean) : clean,
      rootPath: "",
      back: [],
      forward: [],
      selectedPath: "",
      selectedPaths: [],
      anchorIndex: -1,
      anchorPath: ""
    }
    root.splitTabs = [tab]
    root.activeSplitTabId = tab.id
  }

  function _captureSplitTab() {
    const at = root._splitTabIndex(root.activeSplitTabId)
    if (at < 0) return
    // Rows already painted for this folder are worth restoring even while the
    // stream's terminal reply is still in flight: the silent refresh replaces
    // them, and a pane that showed its contents must not come back blank with
    // a spinner because the switch happened one frame early. A folder that is
    // still navigating has cleared its rows, so its snapshot stays empty.
    const listing = root.splitDir !== "" && root.splitError === ""
        && (!root.splitLoading || root.splitBaseEntries.length > 0)
      ? root._splitListingSnapshot() : null
    const rootPath = root.splitRootBrowseActive ? root._splitRootBrowsePath : ""
    const next = root.splitTabs.slice()
    next[at] = Object.assign({}, next[at], {
      dir: root.splitDir,
      rootPath: rootPath,
      back: root._splitBack.slice(),
      forward: root._splitForward.slice(),
      selectedPath: root.splitSelectedPath,
      selectedPaths: root.splitSelectedPaths.slice(),
      selectedKeys: root.splitSelectedKeys.slice(),
      selectedKey: root.splitSelectedKey,
      anchorIndex: root.splitAnchorIndex,
      anchorPath: root.splitAnchorPath,
      listing: listing,
      listingUse: ++root._tabListingUse
    })
    root.splitTabs = Listing.trimTabListings(next, root._tabListingBudget)
  }

  function _syncSplitTabLocation() {
    if (root.splitTabs.length === 0) {
      root._ensureSplitTab(root.splitDir)
      return
    }
    if (root._splitTabIndex(root.activeSplitTabId) < 0)
      root.activeSplitTabId = String(root.splitTabs[0].id ?? "")
    root._captureSplitTab()
  }

  function _applySplitTab(tab) {
    if (!tab) return
    root._pendingSplitScroll = ""
    const storedRoot = String(tab.rootPath ?? "")
    const target = String(tab.dir ?? "")
    root._splitRootBrowsePath = storedRoot !== ""
      && (target === storedRoot || target.startsWith(storedRoot + "/"))
      ? storedRoot : ""
    const selectedPaths = Array.isArray(tab.selectedPaths) ? tab.selectedPaths.slice() : []
    root._splitBack = Array.isArray(tab.back) ? tab.back.slice() : []
    root._splitForward = Array.isArray(tab.forward) ? tab.forward.slice() : []
    // A split tab left on another folder paints its own rows first, then the
    // quiet refresh below catches anything that changed while it was hidden.
    const cached = tab.listing ?? null
    const cachedHere = cached !== null && target !== ""
      && String(cached.dir ?? "") === target
    if (cachedHere) {
      root.splitDir = target
      root._applySplitListing(cached)
      root._rebuildSplit()
    }
    root._loadSplitDir(tab.dir, false, tab.selectedPath, cachedHere)
    const selectedKeys = Array.isArray(tab.selectedKeys) && tab.selectedKeys.length === selectedPaths.length
      ? tab.selectedKeys.map(String) : root._keysForPaths(selectedPaths, root.splitRows)
    root._setSplitSelection(selectedKeys, selectedPaths,
      String(tab.selectedKey ?? selectedKeys[selectedKeys.length - 1] ?? ""),
      String(tab.selectedPath ?? ""))
    root.splitAnchorIndex = Number(tab.anchorIndex) || -1
    root.splitAnchorPath = String(tab.anchorPath ?? "")
    root.activePane = "split"
  }

  function _activateSplitTab(id) {
    if (id === root.activeSplitTabId) {
      root.activePane = "split"
      return
    }
    const at = root._splitTabIndex(id)
    if (at < 0) return
    root._captureSplitTab()
    const tab = root.splitTabs[at]
    root.activeSplitTabId = id
    root._applySplitTab(tab)
  }

  function _newSplitTab(path, focus) {
    root._captureSplitTab()
    const clean = Listing.normalizeLocation(String(path ?? root.splitDir ?? root.dir), Paths.home)
    if (clean === "" || clean === "trash:") return ""
    const tab = {
      id: "split-tab-" + (++root._splitTabSeq),
      dir: root._unrootedLocation(clean),
      // A split pane always starts normal, even when it is opened beside a
      // root tab; elevation is opt-in per tab.
      rootPath: "",
      back: [],
      forward: [],
      selectedPath: "",
      selectedPaths: [],
      anchorIndex: -1,
      anchorPath: ""
    }
    root.splitTabs = root.splitTabs.concat([tab])
    if (focus !== false) root._activateSplitTab(tab.id)
    return tab.id
  }

  function _closeSplitTab(id) {
    const at = root._splitTabIndex(id)
    if (at < 0) return
    if (root.splitTabs.length <= 1) {
      // Closing the only tab retires the pane's location instead of parking
      // it off-screen. Reopening split view then starts beside the main pane
      // rather than restoring the folder that was just closed.
      root._closeSplitSearch(false)
      ++root._splitGen
      if (root.splitLoading)
        root._request("cancelRead", { replaceKey: "splitDirectory" })
      root.splitTabs = []
      root.activeSplitTabId = ""
      root.splitDir = ""
      root._splitBack = []
      root._splitForward = []
      root._clearTreeCache(true)
      root.splitBaseEntries = []
      root.splitRows = []
      root.splitLoading = false
      root.splitError = ""
      root._setSplitSelection([], [], "", "")
      root.splitAnchorIndex = -1
      root.splitAnchorPath = ""
      root.splitDirOwner = ""
      root.splitDirInGitRepo = false
      root.splitDirWritable = false
      root.splitDirWritableReason = ""
      root.splitFreeBytes = -1
      root._splitRootBrowsePath = ""
      root._splitRootBrowseTarget = ""
      root._splitRootBrowseBusy = false
      root.splitOpen = false
      root.activePane = "main"
      root._releaseRootMountIfUnused()
      return
    }
    root._captureSplitTab()
    const wasActive = id === root.activeSplitTabId
    const remaining = root.splitTabs.slice()
    remaining.splice(at, 1)
    root.splitTabs = remaining
    if (!wasActive) {
      root._releaseRootMountIfUnused()
      return
    }
    const next = remaining[Math.min(at, remaining.length - 1)]
    root.activeSplitTabId = next.id
    root._applySplitTab(next)
    root._releaseRootMountIfUnused()
  }

  function _cycleSplitTab(delta) {
    if (root.splitTabs.length < 2) return
    const at = Math.max(0, root._splitTabIndex(root.activeSplitTabId))
    const next = (at + delta + root.splitTabs.length) % root.splitTabs.length
    root._activateSplitTab(root.splitTabs[next].id)
  }

  function _ensureSplitView() {
    if (root.splitTabs.length === 0) {
      root._newSplitTab(root.splitDir !== "" ? root.splitDir : root.dir, true)
      return
    }
    if (root.splitDir === "" || root.activeSplitTabId === "") {
      const preferred = root.activeSplitTabId !== ""
        ? root.activeSplitTabId : String(root.splitTabs[0].id)
      root._activateSplitTab(preferred)
    } else {
      root.activePane = "split"
    }
  }

  function _loadSplitDir(path, remember, selectPath, silent, password, username) {
    let clean = Listing.normalizeLocation(String(path ?? ""), Paths.home)
    if (clean === "" || clean === "trash:") return
    // Without split elevation, never load the backend's private admin tree:
    // a split opened from a root tab mirrors the real folder unprivileged.
    if (root._splitRootBrowsePath === "")
      clean = root._unrootedLocation(clean)
    const hadRoot = root._splitRootBrowsePath !== ""
    // Navigating outside the admin tree retires elevation for this split tab.
    if (hadRoot && clean !== root._splitRootBrowsePath
        && !clean.startsWith(root._splitRootBrowsePath + "/"))
      root._splitRootBrowsePath = ""
    // A refresh of the same folder keeps the open search and the selection;
    // navigation to another folder retires both.
    const changed = clean !== root.splitDir
    if (changed) {
      root._rememberScroll(true, root.splitDir)
      root._pendingSplitScroll = clean
    }
    if (changed && root.splitSearchOpen) root._closeSplitSearch(false)
    root._ensureSplitTab(clean)
    if (root.splitTabs.length === 0) return
    if (remember !== false && root.splitDir !== "" && changed) {
      root._splitBack = root._splitBack.concat([root.splitDir])
      root._splitForward = []
    }
    const generation = ++root._splitGen
    root._splitPage.adopt(null)
    if (changed) root._clearTreeCache(true)
    root.splitDir = clean
    if (selectPath !== undefined) {
      const path = String(selectPath ?? "")
      const paths = path ? [path] : []
      const keys = root._keysForPaths(paths, root.splitRows)
      root._setSplitSelection(keys, paths, keys[0] ?? "", path)
      root.splitAnchorIndex = -1
      root.splitAnchorPath = ""
    } else if (changed) {
      root._setSplitSelection([], [], "", "")
      root.splitAnchorIndex = -1
      root.splitAnchorPath = ""
    }
    const quiet = silent === true
    if (!quiet) {
      root.splitLoading = true
      root.splitError = ""
    }
    root._syncSplitTabLocation()
    if (hadRoot && root._splitRootBrowsePath === "") root._releaseRootMountIfUnused()
    const paintBatches = !quiet && (changed || root.splitBaseEntries.length === 0)
    const live = () => generation === root._splitGen && root.splitDir === clean
    const stream = { entries: [], pending: [], signature: "", paint: paintBatches, live }
    const remote = root._isRemoteUri(clean)
    const wantStream = paintBatches || remote
    if (remote || root._splitRootBrowsePath !== "")
      root._request("unwatch", { watchSlot: "split" })
    if (changed) {
      root.splitBaseEntries = []
      root._rebuildSplit()
    }
    root._request("list", {
      path: clean,
      showHidden: true,
      username: String(username ?? ""),
      password: String(password ?? ""),
      replaceKey: "splitDirectory",
      watchSlot: "split",
      stream: wantStream
    }, result => {
      if (!live()) return
      root._flushListing(stream, true)
      const painted = result.streamed === true && stream.paint && stream.entries.length > 0
        && (!root.splitSearchOpen || root.splitQueryMode === "filter")
        && stream.signature === root._listingOrder(true).signature
      if (!painted)
        root.splitBaseEntries = result.streamed === true ? stream.entries : result.entries ?? []
      root._splitPage.adopt(result)
      root.splitDirKey = String(result.rootKey ?? "")
      root.splitDirOwner = String(result.owner ?? "")
      root.splitDirInGitRepo = result.inGitRepo === true
      root.splitDirWritable = result.writable === true
      root.splitDirWritableReason = String(result.writableReason ?? "")
      root.splitFreeBytes = Number(result.freeBytes)
      root.splitError = ""
      if (!painted) root._rebuildSplit()
      if (result.inGitRepo === true)
        root._requestGitSigns(clean, true, false)
      if (root.splitDetailsActive) splitList?.forceLayout()
      root.splitLoading = false
      if (root._pendingSplitScroll === clean) {
        root._pendingSplitScroll = ""
        root._restoreScroll(true, clean)
      }
      root._pruneSplitSelection()
      Qt.callLater(root._restoreParkedSplitScroll)
    }, error => {
      root._dropListingFlush(stream, true)
      if (!live()) return
      if (root._pendingSplitScroll === clean) root._pendingSplitScroll = ""
      if (root._isRemoteUri(clean) && error.code === "auth-required") {
        root.splitLoading = false
        root._promptRemoteAuth(clean, "split", username)
        return
      }
      root.splitBaseEntries = []
      root.splitRows = []
      root._syncSplitRows()
      root.splitDirOwner = ""
      root.splitDirInGitRepo = false
      root.splitDirWritable = false
      root.splitDirWritableReason = ""
      root.splitFreeBytes = -1
      root.splitLoading = false
      root.splitError = String(error.message ?? "Could not read this folder")
    }, wantStream ? message => {
      if (live()) root._queueListing(stream, message, true)
    } : null)
  }

  function _toggleSplitView() {
    if (root.splitOpen) {
      root._closeSplitSearch(false)
      if (root.splitBaseEntries.length > root._tabListingBudget) {
        root._parkedSplitScroll = {
          tab: root.activeSplitTabId,
          dir: root.splitDir,
          views: root._splitScrollViews().map(view => ({
            x: view.contentX, y: view.contentY - view.originY
          }))
        }
      }
      root.splitOpen = false
      return
    }
    if (root.trashOpen || root.dir === "") {
      root._showNotice("Open a folder before starting split view")
      return
    }
    root.activePane = "split"
    root.splitOpen = true
    root._ensureSplitView()
  }

  function _openInSplit(path) {
    if (root.splitOpen) return
    // A network URI is already a location: normalizePath would fold its
    // scheme into a local path. Remote rows (and mounted drives) open
    // split at the URI as written.
    const clean = root._isRemoteUri(String(path ?? "")) ? String(path)
      : FilePickerModel.normalizePath(String(path ?? ""), Paths.home)
    if (clean === "" || clean === "trash:") return
    root._newSplitTab(clean, true)
    root.splitOpen = true
    root.activePane = "split"
  }

  onSplitOpenChanged: {
    root._scheduleSessionSave()
    // The shared preference is the template fresh windows seed from;
    // this window's own property stays authoritative for its lifetime.
    root.controller?.app?.setPref("splitOpen", root.splitOpen)
    if (!root.splitOpen) {
      splitReloadTimer.stop()
      root._parkedSplitGen = ++root._splitGen
      root._splitPage.adopt(null)
      root.splitLoading = false
      root._request("cancelRead", { replaceKey: "splitDirectory" })
      root._request("unwatch", { watchSlot: "split" })
      root._splitDragWidth = 0
      root.activePane = "main"
      Qt.callLater(root._evictParkedSplitListing)
      return
    }
    root._loadFolderView(true)
    const resumeWatch = root._parkedSplitGen === root._splitGen && root.splitDir !== ""
    root._ensureSplitView()
    if (resumeWatch && root._parkedSplitGen === root._splitGen) {
      const warm = root._parkedSplitScroll === null || root.splitBaseEntries.length > 0
      root._loadSplitDir(root.splitDir, false, undefined, warm)
    }
  }

  function _splitRowForPath(path) {
    return root._rowForPathIn(path, true)
  }

  function _selectSplitRow(path) {
    root.activePane = "split"
    const row = root._splitRowForPath(path)
    if (row === null) return
    if (root.pathEditing || root._queryFieldFocused()) root._focusView()
    const key = root._rowIdentity(row)
    const displayPath = String(row.path ?? "")
    root._setSplitSelection([key], [displayPath], key, displayPath)
    root.splitAnchorIndex = root._anchorIndexForPath(displayPath, true)
    root.splitAnchorPath = String(row.path ?? "")
    root._captureSplitTab()
  }

  function _setSplitSelection(keys, paths, currentKey, currentPath) {
    root.splitSelectedKeys = keys
    root._writingSplitSelection = true
    try {
      root.splitSelectedPaths = paths
    } finally {
      root._writingSplitSelection = false
    }
    root.splitSelectedPath = currentPath
    root.splitSelectedKey = currentKey
  }

  function _selectSplitIndex(index, modifiers, silent) {
    if (root.splitTreeActive) {
      const displayIndex = root._displayRowIndex(index, true)
      if (displayIndex >= 0) root._selectDisplayIndex(displayIndex, true, modifiers, silent)
      return
    }
    const rows = root.splitRows
    if (index < 0 || index >= rows.length) return
    if (root.pathEditing || root._queryFieldFocused()) root._focusView()
    const row = rows[index]
    const path = String(row.path ?? "")
    const key = root._rowIdentity(row)
    const ctrl = (modifiers & Qt.ControlModifier) !== 0
    const shift = (modifiers & Qt.ShiftModifier) !== 0
    root.activePane = "split"
    if (shift && root.splitAnchorIndex >= 0) {
      const grouped = root.splitGroupKey !== "none"
        ? root._displayRangeRows(root.splitAnchorIndex, index, true) : null
      if (grouped !== null) {
        root._setSplitSelection(grouped.map(item => root._rowIdentity(item)),
          grouped.map(item => item.path), key, path)
      } else {
        const from = Math.min(root.splitAnchorIndex, index)
        const to = Math.max(root.splitAnchorIndex, index)
        const next = []
        const keys = []
        for (let i = from; i <= to; i++) {
          next.push(rows[i].path)
          keys.push(root._rowIdentity(rows[i]))
        }
        root._setSplitSelection(keys, next, key, path)
      }
    } else if (ctrl) {
      const next = root.splitSelectedPaths.slice()
      const keys = root.splitSelectedKeys.slice()
      const at = keys.indexOf(key)
      if (at >= 0) {
        keys.splice(at, 1)
        next.splice(at, 1)
      } else {
        keys.push(key)
        next.push(path)
      }
      // The active row must stay inside the selection. Ctrl-clicking a row
      // out of a group otherwise leaves the preview and status on a row the
      // user just deselected.
      const stillSelected = at < 0
      root._setSplitSelection(keys, next,
        stillSelected ? key : (keys.length > 0 ? keys[keys.length - 1] : ""),
        stillSelected ? path : (next.length > 0 ? next[next.length - 1] : ""))
      root.splitAnchorIndex = index
      root.splitAnchorPath = path
    } else {
      root._setSplitSelection([key], [path], key, path)
      root.splitAnchorIndex = index
      root.splitAnchorPath = path
    }
    if (silent !== true) root._revealSplit(index)
    root._captureSplitTab()
  }

  function _revealSplit(index) {
    if (index < 0 || index >= root.splitRows.length) return
    const displayIndex = root._displayRowIndex(index, true)
    if (displayIndex < 0) return
    if (root._paneGroupedGrid(true)) {
      root._groupedReveal(displayIndex, true, false)
      return
    }
    const view = root._viewForMode(root.splitViewMode, true)
    if (!view) return
    view.positionViewAtIndex(displayIndex, root.splitViewMode === "details"
      ? ListView.Contain : GridView.Contain)
  }

  function _clearSplitSelection() {
    root._setSplitSelection([], [], "", "")
    root.splitAnchorIndex = -1
    root.splitAnchorPath = ""
    root._captureSplitTab()
  }

  function _selectAllSplit() {
    const tree = root.splitTreeActive
    const rows = tree ? root._splitViewModelRows : root.splitRows
    const next = []
    const keys = []
    for (let i = 0; i < rows.length; i++) {
      if (!root._isRealDisplayRow(rows[i])) continue
      next.push(String(rows[i].path ?? ""))
      keys.push(root._rowIdentity(rows[i]))
    }
    root._setSplitSelection(keys, next,
      keys.length > 0 ? keys[keys.length - 1] : "",
      next.length > 0 ? next[next.length - 1] : "")
    root.splitAnchorPath = next.length > 0 ? next[0] : ""
    root.splitAnchorIndex = next.length > 0
      ? root._anchorIndexForPath(next[0], true) : -1
    root._captureSplitTab()
  }

  function _rowForSelectionIdentity(key, path, split) {
    const direct = root._rowForKey(key, split)
    if (direct !== null) return direct
    const pathText = String(path ?? "")
    if (pathText === "") return null
    if (key === path || key === "") {
      const known = root._knownPathKeys[pathText]
      if (known !== undefined) {
        const byKey = root._rowForKey(String(known), split)
        if (byKey !== null) return byKey
      }
      return root._rowForPathIn(pathText, split)
    }
    return null
  }

  function _anchorIndexForPath(path, split) {
    const text = String(path ?? "")
    if (text === "") return -1
    if (split ? root.splitTreeActive : root.treeActive) {
      const map = split ? root._splitDisplayIndex : root._displayIndex
      const known = root._knownPathKeys[text]
      if (map !== null && known !== undefined && map[String(known)] !== undefined)
        return map[String(known)]
      const display = split ? root._splitViewModelRows : root._viewModelRows
      for (let i = 0; i < display.length; i++) {
        const row = display[i]
        if (row && row.groupHeader !== true && row.collapsedPlaceholder !== true
            && String(row.path ?? "") === text)
          return i
      }
    }
    return root._pathRowIndex(text, split)
  }

  function _pruneSelectionFor(split) {
    if (split === true) root._pruneSplitSelection()
    else root._pruneSelection()
  }

  function _pruneSplitSelection() {
    const identities = root.splitSelectedKeys
    const paths = root.splitSelectedPaths
    const keepPaths = []
    const keepKeys = []
    for (let i = 0; i < identities.length; i++) {
      const row = root._rowForSelectionIdentity(identities[i], paths[i], true)
      if (row !== null) {
        keepKeys.push(root._rowIdentity(row))
        keepPaths.push(String(row.path ?? ""))
      }
    }
    root._setSplitSelection(keepKeys, keepPaths,
      keepKeys.includes(root.splitSelectedKey) ? root.splitSelectedKey
        : (keepKeys.length > 0 ? keepKeys[keepKeys.length - 1] : ""),
      keepPaths.includes(root.splitSelectedPath) ? root.splitSelectedPath
        : (keepPaths.length > 0 ? keepPaths[keepPaths.length - 1] : ""))
    const keep = keepPaths
    if (keep.length === 0 || root.splitAnchorPath === ""
        || !keep.includes(root.splitAnchorPath)) {
      root.splitAnchorIndex = root.splitAnchorPath !== "" && keep.length > 0
        ? root._anchorIndexForPath(root.splitAnchorPath, true) : -1
      if (root.splitAnchorIndex < 0) root.splitAnchorPath = ""
    } else {
      // The anchor is a stable path, not an index: sorting or filtering moves
      // rows, and shift-click must still extend from the row the user chose.
      root.splitAnchorIndex = root._anchorIndexForPath(root.splitAnchorPath, true)
      if (root.splitAnchorIndex < 0) root.splitAnchorPath = ""
    }
    root._captureSplitTab()
  }

  function _goSplitBack() {
    if (root._splitBack.length === 0) return
    const path = root._splitBack[root._splitBack.length - 1]
    const select = root._backSelection(path, root.splitDir)
    root._splitBack = root._splitBack.slice(0, -1)
    root._splitForward = root._splitForward.concat([root.splitDir])
    root._loadSplitDir(path, false, select)
  }

  function _goSplitForward() {
    if (root._splitForward.length === 0) return
    const path = root._splitForward[root._splitForward.length - 1]
    root._splitForward = root._splitForward.slice(0, -1)
    root._splitBack = root._splitBack.concat([root.splitDir])
    root._loadSplitDir(path, false)
  }

  function _goSplitUp() {
    if (root.splitDir === "" || root.splitDir === "/") return
    const parent = root._parentLocation(root.splitDir)
    if (parent === "" || parent === root.splitDir) return
    root._loadSplitDir(parent, true)
  }

  function _activateSplitRow(entry) {
    if (!entry) return
    if (root._denyRestrictedFolder(entry, true)) return
    if (entry.isDir === true) {
      root._loadSplitDir(entry.path)
      return
    }
    if (root._promptExecutable(entry, true)) return
    root._openFiles([root._rowIdentity(entry)])
  }

  function _splitResizePress(sceneX) {
    root._splitResizeStartX = sceneX
    root._splitResizeStartWidth = root.splitPaneWidth
  }

  function _splitResizeMove(sceneX) {
    const delta = sceneX - root._splitResizeStartX
    const maximum = Math.max(240, root.fileViewWidth - 240)
    root._splitDragWidth = Math.max(240,
      Math.min(maximum, root._splitResizeStartWidth - delta))
  }

  function _splitResizeEnd() {
    if (root._splitDragWidth > 0)
      root.controller.app.setPref("splitWidth", Math.round(root._splitDragWidth))
    root._splitDragWidth = 0
  }

  function adoptRequest() {
    // Requests are addressed to one window: every window hears the
    // facade's serial change, but only the addressed window takes its
    // request, and a fresh window with nothing addressed falls through
    // to its own startup folder.
    const request = root.controller.app.takeRequestFor(root._windowKey)
    const newTabs = request !== null ? Math.max(0, Number(request.newTabs ?? 0)) : 0
    if (request !== null && request.path !== undefined && String(request.path) === "trash:") {
      root._openTrash(true)
      root._queueNewTabs(newTabs)
      return
    }
    if (request !== null && request.path !== undefined && String(request.path) !== "") {
      root._openPath(String(request.path), "", "",
        Array.isArray(request.selectPaths) ? request.selectPaths : [])
      root._queueNewTabs(newTabs)
      return
    }
    if (request !== null || root.dir === "") root._openStartupDir()
    root._queueNewTabs(newTabs)
  }

  function _openPath(path, password, username, selectPaths) {
    const raw = String(path ?? "").trim()
    const remote = root._isRemoteUri(raw)
    const clean = remote ? raw : FilePickerModel.normalizePath(raw)
    if (clean === "") {
      root._openStartupDir()
      return
    }
    const generation = root._replacePathProbe(remote ? "openPath" : "")
    root._request("stat", {
      path: clean,
      countChildren: false,
      username: String(username ?? ""),
      password: String(password ?? ""),
      replaceKey: "openPath"
    }, result => {
      if (generation !== root._openPathGen) return
      root._remotePathProbe = ""
      if (result.isDir === true) {
        root._navigate(clean, false)
        // ShowItems selections land after the listing settles, through
        // the same pending-selection edge single-path opens use.
        if (Array.isArray(selectPaths) && selectPaths.length > 0)
          root._pendingSelectPaths = selectPaths.map(String)
        return
      }
      const parent = String(result.parent ?? root._parentLocation(clean))
      if (parent !== "") root._navigate(parent, false, clean)
    }, error => {
      if (generation !== root._openPathGen) return
      root._remotePathProbe = ""
      if (remote && error.code === "auth-required") {
        root._firstLoad = false
        root._promptRemoteAuth(clean, "main", username)
        return
      }
      root._showNotice(error.message ?? "This path does not exist", true)
      if (remote) {
        if (root.dir === "") root._navigate(Paths.home, false)
        return
      }
      const parent = root._parentLocation(clean)
      if (parent !== clean && parent !== "") root._navigate(parent, false)
      else root._navigate(Paths.home, false)
    })
  }

  function _navigate(path, remember, selectPath) {
    root._replacePathProbe()
    root.activePane = "main"
    if (root.renamingPath !== "") {
      root.renamingPath = ""
      root.renameDraft = ""
      root.renameBusy = false
    }
    if (String(path ?? "") === "trash:") {
      root._openTrash(remember)
      return true
    }
    const clean = Listing.normalizeLocation(String(path ?? ""), Paths.home)
    if (clean === "") return false
    const hadRoot = root._rootBrowsePath !== ""
    // Browsing outside the admin tree retires this tab's elevation. Without
    // this, a sidebar place would leave the tab red with no visible banner.
    if (hadRoot && clean !== root._rootBrowsePath
        && !clean.startsWith(root._rootBrowsePath + "/"))
      root._rootBrowsePath = ""
    const wasTrash = root.trashOpen
    root._rememberScroll(false, wasTrash ? "trash:" : root.dir)
    if (wasTrash) {
      if (remember !== false) root._back = root._back.concat(["trash:"])
      root._forward = []
    }
    if (remember !== false && !wasTrash && root.dir !== "" && clean !== root.dir) {
      root._back = root._back.concat([root.dir])
      root._forward = []
    }
    root._closeMenus()
    root._closePrompt()
    root._closeSearch(false)
    root.pathEditing = false
    root.trashOpen = false
    root.dir = clean
    root._pendingMainScroll = clean
    root._setSelection([], [], "", "")
    root.anchorIndex = -1
    root.anchorPath = ""
    root._pendingSelect = String(selectPath ?? "")
    root._firstLoad = true
    root._resetScroll()
    // Admission may fail synchronously. Clear only the previous listing.
    root._clearListing()
    root._loadDir()
    root._scrollCrumbs()
    root._syncTabLocation()
    if (!root.rootBrowseActive) root.controller.app.noteDirectory(clean)
    if (hadRoot && root._rootBrowsePath === "") root._releaseRootMountIfUnused()
    root._flushPendingNewTabs()
    return true
  }

  function _openTrash(remember) {
    root._replacePathProbe()
    root.activePane = "main"
    if (root.trashOpen) return true
    root._rememberScroll(false, root.dir)
    if (remember !== false && root.dir !== "") {
      root._back = root._back.concat([root.dir])
      root._forward = []
    }
    root._closeMenus()
    root._closePrompt()
    root._closeSearch(false)
    root.pathEditing = false
    const hadRoot = root._rootBrowsePath !== ""
    root._rootBrowsePath = ""
    root.trashOpen = true
    root._pendingMainScroll = "trash:"
    root._setSelection([], [], "", "")
    root.anchorIndex = -1
    root.anchorPath = ""
    root._pendingSelect = ""
    root._pendingSelectPaths = []
    root._resetScroll()
    root._clearListing()
    root._loadTrash()
    root._scrollCrumbs()
    root._syncTabLocation()
    if (hadRoot) root._releaseRootMountIfUnused()
    return true
  }

  function _loadTrash(silent) {
    const generation = ++root._loadGen
    root._page.adopt(null)
    if (silent !== true) {
      root.loading = true
      root.loadError = ""
    }
    root._closeSearch(false)
    root._request("unwatch", {})
    root._request("trashList", { replaceKey: "directory" }, result => {
      if (generation !== root._loadGen || !root.trashOpen) return
      root.baseEntries = Array.isArray(result.entries) ? result.entries : []
      root.dirOwner = ""
      root.dirInGitRepo = false
      root.dirWritable = false
      root.dirWritableReason = ""
      root.freeBytes = -1
      root.dirKey = ""
      root._page.adopt(null)
      root.loading = false
      root._firstLoad = false
      root._rebuild()
      if (root._pendingMainScroll === "trash:") {
        root._pendingMainScroll = ""
        root._restoreScroll(false, "trash:")
      }
      root._pruneSelection()
      Qt.callLater(root._loadInitialPlaces)
    }, error => {
      if (generation !== root._loadGen) return
      if (root._pendingMainScroll === "trash:") root._pendingMainScroll = ""
      root.baseEntries = []
      root.rows = []
      root._syncRows()
      root.loading = false
      root.loadError = String(error.message ?? "Could not read the Trash")
      root._showNotice(root.loadError, true)
      Qt.callLater(root._loadInitialPlaces)
    })
  }

  function _loadDir(streamed, silent) {
    if (root.dir === "") return
    // Navigation clears the listing and can stream. A reload keeps the old
    // rows on screen for selection/scroll stability, so it must replace the
    // whole array at the end instead of merging a second copy of every path.
    // A silent load revalidates rows a tab already restored, so it must not
    // flash the status spinner or stream a second copy over the cached rows.
    const quiet = silent === true
    const requested = root.dir
    root._listingTracePending = true
    const paintBatches = streamed !== false && !quiet
    const remote = root._isRemoteUri(requested)
    const wantStream = paintBatches || remote
    if (remote) Qt.callLater(root._loadInitialPlaces)
    if (remote || root._rootBrowsePath !== "") root._request("unwatch", {})
    const generation = ++root._loadGen
    root._page.adopt(null)
    if (!quiet) {
      root.loading = true
      root.loadError = ""
    }
    const live = () => generation === root._loadGen && root.dir === requested
    const stream = { entries: [], pending: [], signature: "", paint: paintBatches, live }
    const applyNow = result => {
      if (!live()) return
      root._flushListing(stream, false)
      // The final reply supplies either the complete array or the metadata
      // for rows that arrived in batches.
      const painted = result.streamed === true && stream.paint && stream.entries.length > 0
        && (!root.searchOpen || root.queryMode === "filter")
        && stream.signature === root._listingOrder(false).signature
      if (!painted)
        root.baseEntries = result.streamed === true ? stream.entries : result.entries ?? []
      root.dirKey = String(result.rootKey ?? "")
      root.dirOwner = String(result.owner ?? "")
      root.dirInGitRepo = result.inGitRepo === true
      root.dirWritable = result.writable === true
      root.dirWritableReason = String(result.writableReason ?? "")
      root.freeBytes = Number(result.freeBytes)
      root._page.adopt(result)
      root.loadError = ""
      root._firstLoad = false
      if (!painted) root._rebuild()
      if (result.inGitRepo === true)
        root._requestGitSigns(requested, false, false)
      if (root.detailsActive && root.listViewRef !== null) root.listViewRef.forceLayout()
      root.loading = false
      root._traceListingFirstPage()
      if (root._pendingMainScroll === requested) {
        root._pendingMainScroll = ""
        root._restoreScroll(false, requested)
      }
      root._pruneSelection()
      root._selectPending()
      Qt.callLater(root._loadInitialPlaces)
      if (root.splitOpen && root.splitDir === "")
        root._loadSplitDir(requested)
    }
    const apply = result => {
      if (!live()) return
      if (root._coldFadePending) {
        root._whenColdFadeDone(function() { applyNow(result) })
        return
      }
      applyNow(result)
    }
    root._request("list", {
      replaceKey: "directory",
      path: requested,
      showHidden: true,
      stream: wantStream
    }, apply, error => {
      root._dropListingFlush(stream, false)
      if (!live()) return
      if (root._pendingMainScroll === requested) root._pendingMainScroll = ""
      if (remote && error.code === "auth-required") {
        root.loading = false
        root._firstLoad = false
        root._promptRemoteAuth(requested, "main")
        return
      }
      root.baseEntries = []
      root.rows = []
      root.dirInGitRepo = false
      root._syncRows()
      root.loading = false
      root.loadError = String(error.message ?? "Could not read this folder")
      root._showNotice(root.loadError, true)
      Qt.callLater(root._loadInitialPlaces)
      if (root._firstLoad && requested !== Paths.home) {
        root._firstLoad = false
        Qt.callLater(function() {
          if (generation === root._loadGen && root.dir === requested)
            root._navigate(Paths.home, false)
        })
      }
    }, wantStream ? message => {
      if (live()) root._queueListing(stream, message, false)
    } : null)
  }

  function _reload() {
    if (root.trashOpen) root._loadTrash()
    else root._loadDir(false)
  }

  // Share the pane's replacement key with navigation and refresh. Hold the
  // bounded page until success so a failed read cannot leave a partial page
  // that a retry would duplicate.
  function _loadMore(split) {
    const page = split ? root._splitPage : root._page
    const requested = split ? root.splitDir : root.dir
    if (!page.cursor || page.loading || !requested
        || (split ? !root.splitOpen || root.splitLoading : root.loading || root.trashOpen)) return
    const generation = split ? root._splitGen : root._loadGen
    const live = () => generation === (split ? root._splitGen : root._loadGen)
      && requested === (split ? root.splitDir : root.dir) && page.loading
    const batch = { entries: [] }
    page.loading = true
    root._request("list", {
      replaceKey: split ? "splitDirectory" : "directory",
      watchSlot: split ? "split" : "main",
      path: requested,
      showHidden: true,
      stream: true,
      cursor: page.cursor,
      snapshot: page.snapshot
    }, result => {
      if (!live()) return
      page.adopt(result)
      const state = { entries: split ? root.splitBaseEntries : root.baseEntries, signature: "" }
      root._mergeListing(state, result.streamed ? batch.entries : result.entries, split)
    }, error => {
      if (!live()) return
      page.loading = false
      if (error.code === "stale-listing") {
        if (split) root._loadSplitDir(requested, false)
        else root._reload()
        return
      }
      root._showNotice(String(error.message ?? "Could not load more entries"), true)
    }, message => {
      if (!live() || !Array.isArray(message.entries)) return
      for (const entry of message.entries) batch.entries.push(entry)
    })
  }

  component ListingContinuation: Text {
    required property bool split
    readonly property ListingPage page: split ? root._splitPage : root._page
    readonly property bool more: page.cursor !== ""
    anchors.left: parent.left
    anchors.leftMargin: Ui.m
    anchors.bottom: parent.bottom
    anchors.bottomMargin: Ui.s
    z: 3
    visible: (more || page.truncated) && !(split
      ? root.splitSearchOpen && root.splitQueryMode === "search"
      : root.searchOpen && root.queryMode === "search")
    text: more ? (page.loading ? "Loading more entries…" : "More entries · Load more")
      : "Directory listing truncated"
    color: Ui.tint("foreground_1", more ? 0.7 : 0.45)
    font.family: Ui.fontFamily
    font.pixelSize: Ui.fontXs
    font.underline: more
    textFormat: Text.PlainText

    MouseArea {
      anchors.fill: parent
      enabled: parent.more && !parent.page.loading
      cursorShape: Qt.ArrowCursor
      onClicked: root._loadMore(parent.split)
    }
  }

  function _refreshFocusedPane() {
    if (root.splitFocused && root.splitDir !== "") {
      root._splitRefresh()
      if (root.splitSearchOpen && root.splitQueryMode === "search"
          && root.splitSearchQuery.trim() !== "")
        root._runSearch("split")
    } else {
      root._reload()
      if (root.searchOpen && root.queryMode === "search"
          && root.searchQuery.trim() !== "")
        root._runSearch("main")
    }
  }

  // A search walks subfolders the directory watcher and the pane listing do
  // not cover. Operations that replace rows in either pane restart the active
  // walks so the result lists match the new tree instead of keeping stale
  // paths or missing new matches. Filter mode only reads the reloaded listing.
  function _refreshSearchWalks() {
    if (root.searchOpen && root.queryMode === "search"
        && root.searchQuery.trim() !== "")
      root._runSearch("main")
    if (root.splitOpen && root.splitSearchOpen && root.splitQueryMode === "search"
        && root.splitSearchQuery.trim() !== "")
      root._runSearch("split")
  }

  function _selectPending() {
    if (root._pendingSelectPaths.length > 0) {
      const wantedPaths = root._pendingSelectPaths.slice()
      root._pendingSelectPaths = []
      const paths = []
      const keys = []
      let anchor = -1
      for (const wantedPath of wantedPaths) {
        const index = root._pathRowIndex(wantedPath, false)
        if (index < 0) continue
        paths.push(wantedPath)
        keys.push(root._rowIdentity(root.rows[index]))
        if (anchor < 0) anchor = index
      }
      if (paths.length > 0) {
        root._setSelection(keys, paths, keys[keys.length - 1], root.selectedPath)
        root.anchorPath = paths[0]
        root.anchorIndex = anchor
        if (root._pendingSelect === "") return
      } else if (root._pendingSelect === "") {
        if (!root.searchOpen)
          root._showNotice("The requested path was not found", true)
        return
      }
    }
    const wanted = root._pendingSelect
    if (wanted === "") return
    root._pendingSelect = ""
    const found = root._pathRowIndex(wanted, false)
    if (found >= 0) root._selectIndex(found, 0, false)
    else if (!root.searchOpen)
      root._showNotice("The requested path was not found", true)
  }

  function _pruneSelection() {
    const identities = root.selectedKeys
    const paths = root.selectedPaths
    const keepPaths = []
    const keepKeys = []
    for (let i = 0; i < identities.length; i++) {
      const row = root._rowForSelectionIdentity(identities[i], paths[i], false)
      if (row !== null) {
        keepKeys.push(root._rowIdentity(row))
        keepPaths.push(String(row.path ?? ""))
      }
    }
    root._setSelection(keepKeys, keepPaths,
      keepKeys.includes(root.selectedKey) ? root.selectedKey
        : (keepKeys.length > 0 ? keepKeys[keepKeys.length - 1] : ""),
      keepPaths.includes(root.selectedPath) ? root.selectedPath
        : (keepPaths.length > 0 ? keepPaths[keepPaths.length - 1] : ""))
    if (keepKeys.length === 0 || root.anchorPath === ""
        || !keepPaths.includes(root.anchorPath)) {
      root.anchorIndex = root.anchorPath !== "" && keepPaths.length > 0
        ? root._anchorIndexForPath(root.anchorPath, false) : -1
      if (root.anchorIndex < 0) root.anchorPath = ""
    } else {
      root.anchorIndex = root._anchorIndexForPath(root.anchorPath, false)
      if (root.anchorIndex < 0) root.anchorPath = ""
    }
  }

  // ---------------------------------------------------------------- tabs

  function _tabTitle(tab) {
    if (!tab) return "New Tab"
    if (tab.trashOpen === true) return "Trash"
    const path = String(tab.dir ?? "")
    if (path === "" || path === "/") return path === "/" ? "File System" : "New Tab"
    const rootPath = String(tab.rootPath ?? "")
    if (rootPath !== "" && path === rootPath) return "Root"
    if (path === Paths.home) return "Home"
    return root._locationName(path)
  }

  function _tabIndex(id) {
    for (let i = 0; i < root.tabs.length; i++) {
      if (root.tabs[i].id === id) return i
    }
    return -1
  }

  // The rows a pane is showing right now. Tabs keep this snapshot so coming
  // back to a folder paints it from memory instead of asking the backend for
  // a listing the window already had.
  function _listingSnapshot() {
    return {
      dir: root.dir,
      trashOpen: root.trashOpen,
      entries: root.baseEntries,
      // Tabs restore the already sorted, filtered rows. Rescanning a large
      // folder is what made a click on a warm tab feel like a directory load.
      rows: root.searchOpen ? null : root.rows,
      order: root._listingOrder(false).signature,
      showHidden: root.prefs.showHidden === true,
      searchOpen: root.searchOpen,
      owner: root.dirOwner,
      inGitRepo: root.dirInGitRepo,
      writable: root.dirWritable,
      writableReason: root.dirWritableReason,
      freeBytes: root.freeBytes,
      dirKey: root.dirKey
    }
  }

  function _applyListing(listing) {
    root.baseEntries = Array.isArray(listing.entries) ? listing.entries : []
    root.dirOwner = String(listing.owner ?? "")
    root.dirInGitRepo = listing.inGitRepo === true
    root.dirWritable = listing.writable === true
    root.dirWritableReason = String(listing.writableReason ?? "")
    root.freeBytes = Number(listing.freeBytes ?? -1)
    root.dirKey = String(listing.dirKey ?? "")
    root._page.adopt(null)
    root.loading = false
    root.loadError = ""
    root._firstLoad = false
  }

  // Root tabs browse the same folders behind a virtual prefix. Painting the
  // visible rows at the real path (or at the admin path when entering root)
  // keeps the view solid while the destination tab revalidates its listing.
  function _relocateListing(listing, fromDir, toDir) {
    if (listing === null || listing === undefined) return null
    if (fromDir === "" || toDir === "" || fromDir === toDir) return listing
    const relocate = path => {
      const text = String(path ?? "")
      if (text === fromDir) return toDir
      if (text.startsWith(fromDir + "/"))
        return toDir + text.substring(fromDir.length)
      return text
    }
    // A raw local path key must never be reused behind an admin prefix.
    const relocateRow = row => Object.assign({}, row, {
      path: relocate(row.path), key: undefined, pathKey: undefined
    })
    const entries = (listing.entries ?? []).map(relocateRow)
    const rows = (listing.rows ?? []).map(relocateRow)
    return Object.assign({}, listing, {
      dir: toDir, dirKey: "", entries: entries, rows: rows
    })
  }

  function _captureActiveTab() {
    const at = root._tabIndex(root.activeTabId)
    if (at < 0) return
    const rootPath = root.rootBrowseActive ? root._rootBrowsePath : ""
    // Only a finished, successful listing is worth keeping. A tab left while
    // its folder is still loading has nothing complete to restore.
    // Root listings are cacheable too. Their virtual paths stay valid for the
    // process-owned admin mount, so returning to an elevated tab can paint
    // immediately instead of blanking the view while it reloads.
    const listing = root.dir !== "" && !root.loading && root.loadError === ""
      ? root._listingSnapshot() : null
    const next = root.tabs.slice()
    next[at] = Object.assign({}, next[at], {
      dir: root.dir,
      trashOpen: root.trashOpen,
      rootPath: rootPath,
      back: root._back.slice(),
      forward: root._forward.slice(),
      selectedPath: root.selectedPath,
      selectedPaths: root.selectedPaths.slice(),
      selectedKeys: root.selectedKeys.slice(),
      selectedKey: root.selectedKey,
      anchorIndex: root.anchorIndex,
      anchorPath: root.anchorPath,
      listing: listing,
      listingUse: ++root._tabListingUse
    })
    root.tabs = Listing.trimTabListings(next, root._tabListingBudget)
  }

  function _syncTabLocation() {
    if (root.activeTabId === "") {
      root.activeTabId = "tab-" + (++root._tabSeq)
      root.tabs = [{
        id: root.activeTabId,
        dir: root.dir,
        trashOpen: root.trashOpen,
        rootPath: root.rootBrowseActive ? root._rootBrowsePath : "",
        back: root._back.slice(),
        forward: root._forward.slice(),
        selectedPath: root.selectedPath,
        selectedPaths: root.selectedPaths.slice(),
        selectedKeys: root.selectedKeys.slice(),
        selectedKey: root.selectedKey,
        anchorIndex: root.anchorIndex,
        anchorPath: root.anchorPath
      }]
      return
    }
    const at = root._tabIndex(root.activeTabId)
    if (at < 0) return
    const next = root.tabs.slice()
    next[at] = Object.assign({}, next[at], {
      dir: root.dir,
      trashOpen: root.trashOpen,
      rootPath: root.rootBrowseActive ? root._rootBrowsePath : "",
      back: root._back.slice(),
      forward: root._forward.slice()
    })
    root.tabs = next
  }

  function _queueNewTabs(count) {
    if (count <= 0) return
    root._pendingNewTabs += count
    root._flushPendingNewTabs()
  }

  function _flushPendingNewTabs() {
    if (root._pendingNewTabs <= 0) return
    if (!root.trashOpen && root.dir === "") return
    const count = root._pendingNewTabs
    root._pendingNewTabs = 0
    for (let i = 0; i < count; i++)
      root._newTab(root.trashOpen ? "trash:" : root.dir, i === count - 1)
  }

  function _newTab(path, focus) {
    root._captureActiveTab()
    const clean = String(path ?? root.dir ?? "")
    const tab = {
      id: "tab-" + (++root._tabSeq),
      dir: clean === "trash:" ? root.dir : root._unrootedLocation(clean),
      trashOpen: clean === "trash:",
      // Elevation never crosses into a new tab, even when the folder came
      // from the admin view. The new tab starts at the real folder instead.
      rootPath: "",
      back: [],
      forward: [],
      selectedPath: "",
      selectedPaths: [],
      anchorIndex: -1,
      anchorPath: ""
    }
    root.tabs = root.tabs.concat([tab])
    if (focus === true) root._activateTab(tab.id)
    return tab.id
  }

  function _openInNewTab(path, focus) {
    const clean = String(path ?? "")
    if (clean === "") return
    if (clean !== "trash:" && !clean.startsWith("/") && !root._isRemoteUri(clean)) return
    // A new tab belongs to the pane the user is working in. This is what makes
    // Ctrl+click/middle-click and the context menu open against the split
    // pane instead of silently jumping back to the left pane.
    if (root.splitFocused) {
      root._newSplitTab(clean, focus === true)
      if (focus === true && !root.splitOpen) root.splitOpen = true
      return
    }
    root._newTab(clean, focus === true)
  }

  function _applyTab(tab) {
    root._replacePathProbe()
    if (!tab) return
    root._pendingMainScroll = ""
    root._closeMenus()
    root._closePrompt()
    root._closeSearch(false)
    root.pathEditing = false
    if (root.renamingPath !== "") {
      root.renamingPath = ""
      root.renameDraft = ""
      root.renameBusy = false
    }
    // Remember what is on screen before elevation changes. A root folder and
    // its real counterpart show the same entries under different paths, so a
    // tab switch can keep the painted rows and only swap the prefix.
    const previousRoot = root.rootBrowseActive ? root._rootBrowsePath : ""
    const previousDir = root.dir
    const previousListing = previousDir !== "" && !root.loading
      && !root.trashOpen && root.loadError === "" ? root._listingSnapshot() : null
    const targetDir = String(tab.dir
      ?? (tab.trashOpen === true ? root.dir : Paths.home))
    const targetTrash = tab.trashOpen === true
    // Elevation belongs to the tab being activated, not to the window. Set
    // it before the listing decisions below so root tabs never reuse an
    // unprivileged snapshot (or vice versa). A tab only stays elevated while
    // its stored folder is inside the admin tree.
    const storedRoot = String(tab.rootPath ?? "")
    root._rootBrowsePath = storedRoot !== ""
      && (targetDir === storedRoot || targetDir.startsWith(storedRoot + "/"))
      ? storedRoot : ""
    // Tabs store location/history/selection, not a private listing. When the
    // target is the folder already on screen the current snapshot is valid,
    // so e.g. Ctrl+T at the same path is instant instead of clearing the rows
    // and asking the backend for a directory the window is already showing.
    const reuseListing = !root.rootBrowseActive && !root.loading
      && !root._firstLoad && root.loadError === "" && targetDir === root.dir
      && targetTrash === root.trashOpen
    // A tab that has been away remembers its own rows. Paint them first, then
    // quietly revalidate: the folder may have changed while it was hidden.
    const targetRealDir = root._rootBrowsePath !== ""
      ? root._displayPath(targetDir, root._rootBrowsePath) : targetDir
    const previousRealDir = previousRoot !== ""
      ? root._displayPath(previousDir, previousRoot) : previousDir
    root._clearTreeCache(false)
    let cached = tab.listing ?? null
    if (cached !== null && String(cached.dir ?? "") !== targetDir) cached = null
    if (cached === null && previousListing !== null
        && previousRealDir === targetRealDir)
      cached = root._relocateListing(previousListing, previousDir, targetDir)
    const cachedHere = cached !== null
      && String(cached.dir ?? "") === targetDir
      && (cached.trashOpen === true) === targetTrash
    root.dir = targetDir
    root.trashOpen = targetTrash
    root._back = Array.isArray(tab.back) ? tab.back.slice() : []
    root._forward = Array.isArray(tab.forward) ? tab.forward.slice() : []
    const selectedPaths = Array.isArray(tab.selectedPaths) ? tab.selectedPaths.slice() : []
    const selectedKeys = Array.isArray(tab.selectedKeys) && tab.selectedKeys.length === selectedPaths.length
      ? tab.selectedKeys.map(String) : root._keysForPaths(selectedPaths, cached?.rows ?? cached?.entries ?? [])
    root._setSelection(selectedKeys, selectedPaths,
      String(tab.selectedKey ?? selectedKeys[selectedKeys.length - 1] ?? ""),
      String(tab.selectedPath ?? ""))
    root.anchorIndex = Number(tab.anchorIndex) || -1
    root.anchorPath = String(tab.anchorPath ?? "")
    root._pendingSelect = ""
    root._pendingSelectPaths = []
    if (cachedHere) {
      root._applyListing(cached)
      root._resetScroll()
      const cachedRows = Array.isArray(cached.rows) && cached.searchOpen !== true
        && cached.order === root._listingOrder(false).signature
        && cached.showHidden === (root.prefs.showHidden === true)
      if (cachedRows) {
        root.rows = cached.rows
        root._syncRows()
      } else {
        root._rebuild()
      }
      root._pruneSelection()
      // Let the cached rows paint before the quiet freshness check touches
      // the backend. It also means a fast tab switch cannot be overtaken by
      // the previous tab's revalidation.
      const switchedTab = root.activeTabId
      Qt.callLater(function() {
        if (root.activeTabId !== switchedTab || root.dir !== targetDir
            || root.trashOpen !== targetTrash) return
        if (root.trashOpen) root._loadTrash(true)
        else root._loadDir(false, true)
      })
    } else if (reuseListing) {
      root._resetScroll()
      root._rebuild()
      root._pruneSelection()
    } else {
      root._clearListing()
      if (root.trashOpen) root._loadTrash()
      else root._loadDir()
    }
    root._scrollCrumbs()
    if (root.dir !== "" && !root.rootBrowseActive) root.controller.app.noteDirectory(root.dir)
  }

  function _activateTab(id) {
    if (id === root.activeTabId) {
      root.activePane = "main"
      return
    }
    const at = root._tabIndex(id)
    if (at < 0) return
    root._captureActiveTab()
    const tab = root.tabs[at]
    root.activeTabId = id
    root._applyTab(tab)
    root.activePane = "main"
  }

  // The split pane is a second workspace, not a child of the left tab. When
  // the last left tab closes, its workspace is empty but the right one is
  // still valid: hand the window to it instead of asking the window to close.
  // Split state is converted into main-tab state, never rebuilt from scratch.
  function _promoteSplitToMain() {
    if (!root.splitOpen || root.splitTabs.length === 0) return false
    root._captureSplitTab()
    const activeAt = Math.max(0, root._splitTabIndex(root.activeSplitTabId))
    const splitScrollY = root.splitDetailsActive ? splitList.contentY
      : root.splitListActive ? splitCompactList.contentY : splitGrid.contentY
    const promoted = []
    for (let i = 0; i < root.splitTabs.length; i++) {
      const tab = root.splitTabs[i]
      // The visible pane can hand off its live listing even when it is
      // too large to keep as an inactive-tab snapshot.
      const listing = i === activeAt && root.splitDir !== "" && root.splitError === ""
          && (!root.splitLoading || root.splitBaseEntries.length > 0)
        ? root._splitListingSnapshot() : tab.listing ?? null
      promoted.push({
        id: "tab-" + (++root._tabSeq),
        dir: String(tab.dir ?? ""),
        trashOpen: false,
        rootPath: String(tab.rootPath ?? ""),
        back: Array.isArray(tab.back) ? tab.back.slice() : [],
        forward: Array.isArray(tab.forward) ? tab.forward.slice() : [],
        selectedPath: String(tab.selectedPath ?? ""),
        selectedPaths: Array.isArray(tab.selectedPaths)
          ? tab.selectedPaths.slice() : [],
        anchorIndex: Number(tab.anchorIndex) || -1,
        anchorPath: String(tab.anchorPath ?? ""),
        listingUse: tab.listingUse ?? 0,
        listing: listing === null ? null : {
          dir: String(tab.dir ?? ""),
          trashOpen: false,
          entries: Array.isArray(listing.entries) ? listing.entries : [],
          rows: null,
          order: "",
          showHidden: root.splitShowHidden,
          searchOpen: false,
          owner: String(listing.owner ?? ""),
          writable: listing.writable === true,
          freeBytes: Number(listing.freeBytes ?? -1),
          truncated: false
        }
      })
    }

    // The promoted pane's view state becomes the main pane's settings, so the
    // rows keep the mode, sort, hidden-file rule and zoom they were shown in.
    root._chooseView(String(root.prefs.splitView ?? root.prefs.view), false)
    root.controller.app.setPref("sortKey", root.splitSortKey)
    root.controller.app.setPref("sortDescending", root.splitSortDescending)
    root.controller.app.setPref("showHidden", root.splitShowHidden)
    root.controller.app.setPref("zoom", root.splitZoom)

    root._closeSplitSearch(false)
    ++root._splitGen
    if (root.splitLoading)
      root._request("cancelRead", { replaceKey: "splitDirectory" })
    root.splitTabs = []
    root.activeSplitTabId = ""
    root.splitDir = ""
    root._splitBack = []
    root._splitForward = []
    root.splitBaseEntries = []
    root.splitRows = []
    root.splitLoading = false
    root.splitError = ""
    root._setSplitSelection([], [], "", "")
    root.splitAnchorIndex = -1
    root.splitAnchorPath = ""
    root.splitDirOwner = ""
    root.splitDirInGitRepo = false
    root.splitDirWritable = false
    root.splitDirWritableReason = ""
    root.splitFreeBytes = -1
    root._splitRootBrowsePath = ""
    root._splitRootBrowseTarget = ""
    root._splitRootBrowseBusy = false
    root.splitOpen = false

    root.activePane = "main"
    root._pendingMainScrollY = splitScrollY
    const active = promoted[Math.min(activeAt, promoted.length - 1)]
    root.tabs = Listing.trimTabListings(promoted, root._tabListingBudget)
    root.activeTabId = String(active.id)
    root._applyTab(active)
    root._releaseRootMountIfUnused()
    root._focusView()
    return true
  }

  function _closeTab(id) {
    const at = root._tabIndex(id)
    if (at < 0) return
    if (root.tabs.length <= 1) {
      if (root._promoteSplitToMain()) return
      root._requestClose()
      return
    }
    const wasActive = root.activeTabId === id
    const remaining = root.tabs.slice()
    remaining.splice(at, 1)
    let nextTab = null
    if (wasActive) nextTab = remaining[Math.min(at, remaining.length - 1)]
    root.tabs = remaining
    if (wasActive) {
      root.activeTabId = nextTab.id
      root._applyTab(nextTab)
      root.activePane = "main"
    }
    root._releaseRootMountIfUnused()
  }

  function _cycleTab(delta) {
    if (root.tabs.length < 2) return
    const at = Math.max(0, root._tabIndex(root.activeTabId))
    const next = (at + delta + root.tabs.length) % root.tabs.length
    root._activateTab(root.tabs[next].id)
  }

  // Alt+1..9 select a position in the active pane's strip; Alt+0 is the tenth.
  function _activateTabNumber(number) {
    const index = Number(number) === 0 ? 9 : Number(number) - 1
    if (!Number.isInteger(index) || index < 0) return
    if (root.splitFocused) {
      if (index >= root.splitTabs.length) return
      root._activateSplitTab(root.splitTabs[index].id)
      return
    }
    if (index >= root.tabs.length) return
    root._activateTab(root.tabs[index].id)
  }

  function _backSelection(path, current) {
    return current !== "" && root._parentLocation(current) === path ? current : ""
  }

  function _goBack() {
    if (root.splitFocused) {
      root._goSplitBack()
      return
    }
    if (root._back.length === 0) return
    const path = root._back[root._back.length - 1]
    const select = root._backSelection(path, root.dir)
    root._back = root._back.slice(0, -1)
    root._forward = root._forward.concat([root.dir])
    root._navigate(path, false, select)
  }

  function _goForward() {
    if (root.splitFocused) {
      root._goSplitForward()
      return
    }
    if (root._forward.length === 0) return
    const path = root._forward[root._forward.length - 1]
    root._forward = root._forward.slice(0, -1)
    root._back = root._back.concat([root.dir])
    root._navigate(path, false)
  }

  function _goUp() {
    if (root.splitFocused) {
      if (root.splitRootBrowseActive
          && root.splitDir === root._splitRootBrowsePath) return
      root._goSplitUp()
      return
    }
    // The admin view's "/" is the filesystem root; going above it would land
    // in the backend's private mount path.
    if (root.rootBrowseActive && root.dir === root._rootBrowsePath) return
    if (root.trashOpen) {
      root._navigate(root.dir !== "" ? root.dir : Paths.home, false)
      return
    }
    if (root.dir === "" || root.dir === "/") return
    const parent = root._parentLocation(root.dir)
    if (parent === "" || parent === root.dir) return
    root._navigate(parent, true)
  }

  function _goHome() {
    if (root.splitFocused) {
      if (root.splitDir !== Paths.home) root._loadSplitDir(Paths.home, true)
      return
    }
    if (root.dir !== Paths.home) root._navigate(Paths.home, true)
  }

  function _focusPane(pane) {
    root.activePane = pane === "split" && root.splitOpen ? "split" : "main"
  }

  onMainViewModeChanged: if (root.viewModel && root.rows && root.rows.length > 0
    && root._pendingRows !== undefined) root._syncRows()
  onSplitViewModeChanged: if (root.splitViewModel && root.splitRows
    && root.splitRows.length > 0 && root._splitPendingRows !== undefined)
    root._syncSplitRows()
  function _refreshGroupProjection() {
    if (root.mainGroupKey !== root._renderedMainGroupKey && root.rows
        && root.rows.length > 0 && root._pendingRows !== undefined) root._syncRows()
    if (root.splitGroupKey !== root._renderedSplitGroupKey && root.splitRows
        && root.splitRows.length > 0
        && root._splitPendingRows !== undefined) root._syncSplitRows()
  }

  // ---------------------------------------------------------------- selection

  function _setSelection(keys, paths, currentKey, currentPath) {
    root.selectedKeys = keys
    root._writingSelection = true
    try {
      root.selectedPaths = paths
    } finally {
      root._writingSelection = false
    }
    root.selectedPath = currentPath
    root.selectedKey = currentKey
  }

  // Hit testing works in display-row coordinates whenever the pane is in
  // tree mode; the rest of the window keeps the root directory row array.
  function _hitRow(index, split) {
    if (index === null || index === undefined || index < 0) return null
    if (split === true ? root.splitTreeActive : root.treeActive)
      return (split === true ? root._splitViewModelRows : root._viewModelRows)[index] ?? null
    const rows = split === true ? root.splitRows : root.rows
    return rows[index] ?? null
  }

  function _displayRowAt(index, split) {
    const rows = split === true ? root._splitViewModelRows : root._viewModelRows
    return rows[index] ?? null
  }

  function _revealDisplayIndex(displayIndex, split) {
    if (displayIndex < 0) return
    const mode = split === true ? root.splitViewMode : root.mainViewMode
    const view = root._viewForMode(mode, split === true)
    if (!view) return
    view.positionViewAtIndex(displayIndex, mode === "details"
      ? ListView.Contain : GridView.Contain)
  }

  function _selectDisplayIndex(displayIndex, split, modifiers, silent) {
    const targetSplit = split === true
    const display = targetSplit ? root._splitViewModelRows : root._viewModelRows
    if (displayIndex < 0 || displayIndex >= display.length) return
    const row = display[displayIndex]
    if (!root._isRealDisplayRow(row)) return
    if (root.pathEditing || root._queryFieldFocused()) root._focusView()
    const path = String(row.path ?? "")
    const key = root._rowIdentity(row)
    const ctrl = (modifiers & Qt.ControlModifier) !== 0
    const shift = (modifiers & Qt.ShiftModifier) !== 0
    const anchor = targetSplit ? root.splitAnchorIndex : root.anchorIndex
    const setSelection = (keys, paths, currentKey, currentPath) => {
      if (targetSplit) root._setSplitSelection(keys, paths, currentKey, currentPath)
      else root._setSelection(keys, paths, currentKey, currentPath)
    }
    if (targetSplit) root.activePane = "split"
    if (shift && anchor >= 0 && anchor < display.length) {
      const from = Math.min(anchor, displayIndex)
      const to = Math.max(anchor, displayIndex)
      const nextPaths = []
      const nextKeys = []
      for (let i = from; i <= to; i++) {
        const item = display[i]
        if (!root._isRealDisplayRow(item)) continue
        nextPaths.push(String(item.path ?? ""))
        nextKeys.push(root._rowIdentity(item))
      }
      setSelection(nextKeys, nextPaths, key, path)
    } else if (ctrl) {
      const nextPaths = (targetSplit ? root.splitSelectedPaths : root.selectedPaths).slice()
      const nextKeys = (targetSplit ? root.splitSelectedKeys : root.selectedKeys).slice()
      const at = nextKeys.indexOf(key)
      if (at >= 0) {
        nextKeys.splice(at, 1)
        nextPaths.splice(at, 1)
      } else {
        nextKeys.push(key)
        nextPaths.push(path)
      }
      const stillSelected = at < 0
      setSelection(nextKeys, nextPaths,
        stillSelected ? key : (nextKeys.length > 0 ? nextKeys[nextKeys.length - 1] : ""),
        stillSelected ? path : (nextPaths.length > 0 ? nextPaths[nextPaths.length - 1] : ""))
      if (targetSplit) {
        root.splitAnchorIndex = displayIndex
        root.splitAnchorPath = path
      } else {
        root.anchorIndex = displayIndex
        root.anchorPath = path
      }
    } else {
      setSelection([key], [path], key, path)
      if (targetSplit) {
        root.splitAnchorIndex = displayIndex
        root.splitAnchorPath = path
      } else {
        root.anchorIndex = displayIndex
        root.anchorPath = path
      }
    }
    if (silent !== true) root._revealDisplayIndex(displayIndex, targetSplit)
    if (targetSplit) root._captureSplitTab()
  }

  function _selectHitIndex(index, split, modifiers, silent) {
    const targetSplit = split === true
    if (targetSplit ? root.splitTreeActive : root.treeActive) {
      root._selectDisplayIndex(index, targetSplit, modifiers, silent)
      return
    }
    if (targetSplit) root._selectSplitIndex(index, modifiers, silent)
    else root._selectIndex(index, modifiers, silent)
  }

  function _selectRowObject(row, split) {
    if (!row) return
    const targetSplit = split === true
    const key = root._rowIdentity(row)
    const path = String(row.path ?? "")
    if (targetSplit) {
      root.activePane = "split"
      root._setSplitSelection([key], [path], key, path)
      root.splitAnchorIndex = root._anchorIndexForPath(path, true)
      root.splitAnchorPath = path
      root._captureSplitTab()
    } else {
      root._setSelection([key], [path], key, path)
      root.anchorIndex = root._anchorIndexForPath(path, false)
      root.anchorPath = path
    }
  }

  function _selectIndex(index, modifiers, silent) {
    if (root.treeActive) {
      const displayIndex = root._displayRowIndex(index, false)
      if (displayIndex >= 0) root._selectDisplayIndex(displayIndex, false, modifiers, silent)
      return
    }
    const rows = root.rows
    if (index < 0 || index >= rows.length) return
    // Selecting from the view is a handoff from the path editor or a query
    // field: the field must give up the keyboard or typing would keep going
    // into it while the row highlights. `_focusView` owns that handoff.
    if (root.pathEditing || root._queryFieldFocused()) root._focusView()
    const row = rows[index]
    const key = root._rowIdentity(row)
    const ctrl = (modifiers & Qt.ControlModifier) !== 0
    const shift = (modifiers & Qt.ShiftModifier) !== 0
    if (shift && root.anchorIndex >= 0) {
      const grouped = root.mainGroupKey !== "none"
        ? root._displayRangeRows(root.anchorIndex, index, false) : null
      if (grouped !== null) {
        root._setSelection(grouped.map(item => root._rowIdentity(item)),
          grouped.map(item => item.path), key, row.path)
      } else {
        const from = Math.min(root.anchorIndex, index)
        const to = Math.max(root.anchorIndex, index)
        const nextPaths = []
        const nextKeys = []
        for (let i = from; i <= to; i++) {
          nextPaths.push(rows[i].path)
          nextKeys.push(root._rowIdentity(rows[i]))
        }
        root._setSelection(nextKeys, nextPaths, key, row.path)
      }
    } else if (ctrl) {
      const nextPaths = root.selectedPaths.slice()
      const nextKeys = root.selectedKeys.slice()
      const at = nextKeys.indexOf(key)
      if (at >= 0) {
        nextKeys.splice(at, 1)
        nextPaths.splice(at, 1)
      } else {
        nextKeys.push(key)
        nextPaths.push(row.path)
      }
      const stillSelected = at < 0
      root._setSelection(nextKeys, nextPaths,
        stillSelected ? key : (nextKeys.length > 0 ? nextKeys[nextKeys.length - 1] : ""),
        stillSelected ? row.path : (nextPaths.length > 0 ? nextPaths[nextPaths.length - 1] : ""))
      root.anchorIndex = index
      root.anchorPath = row.path
    } else {
      root._setSelection([key], [row.path], key, row.path)
      root.anchorIndex = index
      root.anchorPath = row.path
    }
    if (silent !== true) root._reveal(index)
  }

  function _collapseSelectionTo(index) {
    if (root.treeActive) {
      if (index < 0 || index >= root._viewModelRows.length
          || root.selectedPaths.length <= 1) return
      root._selectDisplayIndex(index, false, Qt.NoModifier, true)
      return
    }
    if (index < 0 || index >= root.rows.length || root.selectedPaths.length <= 1)
      return
    root._selectIndex(index, Qt.NoModifier, true)
  }

  function _collapseSplitSelectionTo(index) {
    if (root.splitTreeActive) {
      if (index < 0 || index >= root._splitViewModelRows.length
          || root.splitSelectedPaths.length <= 1) return
      root._selectDisplayIndex(index, true, Qt.NoModifier, true)
      return
    }
    if (index < 0 || index >= root.splitRows.length
        || root.splitSelectedPaths.length <= 1) return
    root._selectSplitIndex(index, Qt.NoModifier, true)
  }

  function _clearSelection() {
    root._setSelection([], [], "", "")
    root.anchorIndex = -1
    root.anchorPath = ""
  }

  function _selectAll() {
    if (root.splitFocused) {
      root._selectAllSplit()
      return
    }
    const tree = root.treeActive
    const rows = tree ? root._viewModelRows : root.rows
    const next = []
    const keys = []
    for (let i = 0; i < rows.length; i++) {
      if (!root._isRealDisplayRow(rows[i])) continue
      next.push(String(rows[i].path ?? ""))
      keys.push(root._rowIdentity(rows[i]))
    }
    root._setSelection(keys, next,
      keys.length > 0 ? keys[keys.length - 1] : "",
      next.length > 0 ? next[next.length - 1] : "")
    root.anchorPath = next.length > 0 ? next[0] : ""
    root.anchorIndex = next.length > 0
      ? root._anchorIndexForPath(next[0], false) : -1
  }

  function _gridColumns() {
    const view = root._viewForMode("icons", false)
    const width = view ? view.width : 0
    return Math.max(1, Math.floor(width / root.cellWidth))
  }

  // A zoom change gives the icon grid a new cell size while the live
  // delegates keep the positions they were laid out with on the old pitch.
  // The scroll range already uses the new pitch, so scrolling to an edge
  // painted a blank band over cells that were still clickable. Re-anchoring
  // the view on its top row makes it lay the items out again; an icon view
  // that was hidden through the zoom gets the same treatment when shown.
  function _reanchorGridView(view, cellWidth, cellHeight) {
    // A hidden view has no frame to repair and would lose the offset it is
    // holding for when it is shown again; its visibility handler catches up.
    if (!view || !view.visible || view.count === 0
        || cellWidth <= 0 || cellHeight <= 0) return
    const columns = Math.max(1, Math.floor(view.width / cellWidth))
    const offset = Math.max(0, view.contentY - view.originY)
    const row = Math.max(0, Math.floor(offset / cellHeight))
    const anchor = Math.min(view.count - 1, row * columns)
    // The view only rebuilds every item position when it lays out from the
    // start. Rebuilding the target row first and then restoring the old
    // offset keeps the scroll spot without leaving the new layout half-built.
    const keptY = view.contentY
    view.positionViewAtBeginning()
    view.positionViewAtIndex(anchor, GridView.Beginning)
    view.contentY = Math.max(root._viewMinScroll(view),
      Math.min(keptY, root._viewMaxScroll(view)))
  }

  property bool _gridReanchorPending: false
  property bool _splitGridReanchorPending: false

  // ListView lays every item out with the height it had when the item was
  // created. Changing the row pitch (zoom, or entering search's denser rows)
  // updates contentHeight from the new pitch immediately, but the live items
  // keep their old positions, so the scroll range reaches past the painted
  // rows and the bottom of a huge folder turns into a blank band. A plain
  // forceLayout rebuilds the item geometry in place; the scroll position is
  // carried over as a fraction of the range so the reader stays on the same
  // part of the folder while the pitch changes underneath them.
  function _relayoutPitchedListView(view) {
    if (!view || !view.visible || view.count === 0) return
    const oldMax = root._viewMaxScroll(view) - root._viewMinScroll(view)
    const fraction = oldMax > 0
      ? Math.max(0, Math.min(1,
        (view.contentY - root._viewMinScroll(view)) / oldMax)) : 0
    view.positionViewAtBeginning()
    view.forceLayout()
    view.contentY = root._viewMinScroll(view)
      + fraction * Math.max(0, view.contentHeight - view.height)
  }

  property bool _detailsRelayoutPending: false
  property bool _splitDetailsRelayoutPending: false

  function _scheduleDetailsRelayout(split) {
    if (split) {
      if (root._splitDetailsRelayoutPending) return
      root._splitDetailsRelayoutPending = true
      Qt.callLater(function() {
        root._splitDetailsRelayoutPending = false
        root._relayoutPitchedListView(splitList)
      })
      return
    }
    if (root._detailsRelayoutPending) return
    root._detailsRelayoutPending = true
    Qt.callLater(function() {
      root._detailsRelayoutPending = false
      root._relayoutPitchedListView(listView)
    })
  }

  onRowHeightChanged: {
    root._scheduleDetailsRelayout(false)
    root._scheduleGroupedRelayout(false)
  }
  onSplitRowHeightChanged: {
    root._scheduleDetailsRelayout(true)
    root._scheduleGroupedRelayout(true)
  }
  onCellWidthChanged: root._scheduleGroupedRelayout(false)
  onCellHeightChanged: root._scheduleGroupedRelayout(false)
  onSplitCellWidthChanged: root._scheduleGroupedRelayout(true)
  onSplitCellHeightChanged: root._scheduleGroupedRelayout(true)

  function _scheduleGroupedRelayout(split) {
    if (!root._paneGroupedGrid(split)) return
    if (split) {
      if (root._splitGroupedRelayoutPending) return
      root._splitGroupedRelayoutPending = true
    } else {
      if (root._groupedRelayoutPending) return
      root._groupedRelayoutPending = true
    }
    Qt.callLater(function() {
      if (split) root._splitGroupedRelayoutPending = false
      else root._groupedRelayoutPending = false
      root._relayoutGroupedView(split)
    })
  }

  function _relayoutGroupedView(split) {
    const mode = split ? root.splitViewMode : root.mainViewMode
    if (mode === "details") return
    const view = root._viewForMode(mode, split)
    if (!view || typeof view.forceLayout !== "function") return
    const index = view.indexAt(view.contentX + 2, view.contentY + 2)
    const item = index >= 0 ? view.itemAtIndex(index) : null
    const fraction = item && item.height > 0
      ? Math.max(0, Math.min(1, (view.contentY - item.y) / item.height)) : 0
    view.forceLayout()
    if (index >= 0) {
      view.positionViewAtIndex(index, 0)
      const again = view.itemAtIndex(index)
      if (again) {
        view.contentY = Math.max(root._viewMinScroll(view), Math.min(
          root._viewMaxScroll(view), again.y + fraction * again.height))
      }
    }
  }

  // cellWidth and cellHeight change together on a zoom, so both handlers
  // would re-anchor and the second call would read the scroll position the
  // first one just moved. One deferred pass keeps the row the user was on.
  function _scheduleGridReanchor(split) {
    if (split) {
      if (root._splitGridReanchorPending) return
      root._splitGridReanchorPending = true
      Qt.callLater(function() {
        root._splitGridReanchorPending = false
        root._reanchorGridView(splitGrid, root.splitCellWidth, root.splitCellHeight)
      })
      return
    }
    if (root._gridReanchorPending) return
    root._gridReanchorPending = true
    Qt.callLater(function() {
      root._gridReanchorPending = false
      root._reanchorGridView(gridView, root.cellWidth, root.cellHeight)
    })
  }

  function _splitGridColumns() {
    const view = root._viewForMode("icons", true)
    const width = view ? view.width : 0
    return Math.max(1, Math.floor(width / root.splitCellWidth))
  }

  function _groupedListRowsPerCol(displayIndex, split) {
    const chunks = split ? root._splitChunks : root._mainChunks
    let chunk = null
    for (let i = 0; i < chunks.length; i++) {
      const candidate = chunks[i]
      if (candidate.chunkCount > 0 && displayIndex >= candidate.firstDisplayIndex
          && displayIndex < candidate.firstDisplayIndex + candidate.chunkCount) {
        chunk = candidate
        break
      }
    }
    if (!chunk) return 1
    const view = root._viewForMode("list", split)
    const colW = split ? root.splitListColumnWidth : root.listColumnWidth
    const cols = Math.max(1, Math.floor((view ? view.width : 0) / colW))
    return FileListLayout.balancedRowsPerCol(chunk.chunkCount, cols)
  }

  function _moveTreeSelection(offset, split, modifiers) {
    const display = split === true ? root._splitViewModelRows : root._viewModelRows
    if (display.length === 0 || offset === 0) return
    const key = root.focusSelectedKey
    let at = -1
    if (key !== "") {
      const map = split === true ? root._splitDisplayIndex : root._displayIndex
      if (map !== null && map[key] !== undefined) at = map[key]
    }
    if (at < 0) at = root._anchorIndexForPath(root.focusSelectedPath, split === true)
    const step = offset > 0 ? 1 : -1
    if (at < 0) at = step > 0 ? -1 : display.length
    let remaining = Math.max(1, Math.abs(offset))
    let pos = at
    while (remaining > 0) {
      pos += step
      if (pos < 0 || pos >= display.length) return
      const row = display[pos]
      if (!root._isRealDisplayRow(row)) continue
      remaining--
    }
    root._selectDisplayIndex(pos, split === true, Number(modifiers) || 0, false)
  }

  function _paneTreeActive(split) {
    return split === true ? root.splitTreeActive : root.treeActive
  }

  function _moveSelection(offset, modifiers) {
    const split = root.splitFocused
    if (root._paneTreeActive(split)) {
      root._moveTreeSelection(offset, split, modifiers)
      return
    }
    const rows = root.focusRows
    if (rows.length === 0) return
    const key = root.focusSelectedKey
    const rowIndex = split ? root._splitRowIndex : root._rowIndex
    let at = key === "" ? root._pathRowIndex(root.focusSelectedPath, split)
      : rowIndex.byKey[key] ?? -1
    if (at < 0) at = offset > 0 ? -1 : rows.length
    at = Math.max(0, Math.min(rows.length - 1, at + offset))
    if (split) root._selectSplitIndex(at, Number(modifiers) || 0, false)
    else root._selectIndex(at, Number(modifiers) || 0, false)
  }

  // Grouped keyboard stepping works on the display projection: group headers
  // are skipped while the arrow stride stays one view step.
  function _moveGroupedSelection(cellDelta, modifiers) {
    const split = root.splitFocused
    const display = split ? root._splitViewModelRows : root._viewModelRows
    const rows = split ? root.splitRows : root.rows
    if (display.length === 0 || rows.length === 0 || cellDelta === 0) return
    const rowIndex = split ? root._splitRowIndex : root._rowIndex
    const key = root.focusSelectedKey
    const current = key === "" ? root._pathRowIndex(root.focusSelectedPath, split)
      : rowIndex.byKey[key] ?? -1
    const at = current >= 0 ? root._displayRowIndex(current, split) : -1
    const step = cellDelta > 0 ? 1 : -1
    let pos = at
    if (at < 0) pos = step > 0 ? -1 : display.length
    let remaining = Math.max(1, Math.abs(cellDelta))
    while (remaining > 0) {
      pos += step
      if (pos < 0 || pos >= display.length) return
      const row = display[pos]
      if (!root._isRealDisplayRow(row)) continue
      remaining--
    }
    const target = root._dataRowIndexForDisplayRow(display[pos], split)
    if (target < 0) return
    if (split) root._selectSplitIndex(target, Number(modifiers) || 0, false)
    else root._selectIndex(target, Number(modifiers) || 0, false)
  }

  function _step(delta, modifiers) {
    const stride = root.focusViewMode === "icons"
      ? (root.splitFocused ? root._splitGridColumns() : root._gridColumns()) : 1
    if (root._paneTreeActive(root.splitFocused)) {
      root._moveTreeSelection(delta, root.splitFocused, modifiers)
      return
    }
    if (root._paneGrouping(root.splitFocused)) {
      root._moveGroupedSelection(delta * stride, modifiers)
      return
    }
    root._moveSelection(delta * stride, modifiers)
  }

  // A conventional list walks one row with Up/Down and a whole column with
  // Left/Right. The icon grid keeps its row-major steps instead.
  function _horizontalStep(delta, modifiers) {
    if (root._paneTreeActive(root.splitFocused)) {
      const split = root.splitFocused
      const row = root.focusSelectedRow
      if (row && row.isDir === true) {
        const expanded = root._treeRowExpanded(row, split)
        if ((delta > 0 && !expanded) || (delta < 0 && expanded)) {
          root._toggleTreeRow(row, split)
          return
        }
      }
      root._moveTreeSelection(delta < 0 ? -1 : 1, split, modifiers)
      return
    }
    if (root._paneGrouping(root.splitFocused)) {
      const split = root.splitFocused
      let stride = 1
      if (root.focusViewMode === "list") {
        const key = root.focusSelectedKey
        const rowIndex = split ? root._splitRowIndex : root._rowIndex
        const dataIndex = key === "" ? root._pathRowIndex(root.focusSelectedPath, split)
          : rowIndex.byKey[key] ?? -1
        const displayIndex = dataIndex >= 0 ? root._displayRowIndex(dataIndex, split) : -1
        stride = displayIndex >= 0
          ? root._groupedListRowsPerCol(displayIndex, split)
          : root._listRowsPerColumn(split)
      }
      root._moveGroupedSelection(delta * stride, modifiers)
      return
    }
    if (root.focusViewMode === "list") {
      root._moveSelection(delta * root._listRowsPerColumn(root.splitFocused), modifiers)
      return
    }
    root._moveSelection(delta, modifiers)
  }

  // A root-owned folder the user cannot enter is the common Permission denied
  // case. Readable root-owned folders such as /usr must stay normal: painting
  // every root-owned directory red would make the filesystem root unusable.
  function _restrictedFolder(row, splitPane) {
    const split = splitPane === true
    return row !== null && row !== undefined
      && (split ? !root.splitRootBrowseActive
        : (!root.trashOpen && !root.rootBrowseActive))
      && row.isDir === true && Number(row.uid) === 0
      && (row.readable !== true || row.executable !== true)
      && !root._isRemoteUri(row.path)
  }

  function _denyRestrictedFolder(row, splitPane) {
    if (!root._restrictedFolder(row, splitPane)) return false
    root._showNotice("Permission denied", true)
    return true
  }

  function _activateRow(row) {
    if (!row) return
    // Trash entries are restored explicitly from the menu or toolbar; a
    // double click must not move files out of the Trash by accident.
    if (root.trashOpen) return
    if (root._denyRestrictedFolder(row)) return
    if (row.isDir === true) {
      root._navigate(row.path, true)
      return
    }
    if (root._promptExecutable(row, false)) return
    root._openFiles([root._rowIdentity(row)])
  }

  function _openSelected() {
    if (root.splitFocused) {
      root._splitOpenSelection()
      return
    }
    const selected = root._selectedRows.slice()
    if (selected.length === 0) return
    if (root.trashOpen) {
      root._restoreSelection()
      return
    }
    // A multi-selection opens its files only. Directories require a single
    // target so one Open action can never launch or navigate to several
    // folders at once.
    if (selected.length > 1) {
      const files = []
      for (let i = 0; i < selected.length; i++) {
        if (selected[i].isDir !== true) files.push(root._rowIdentity(selected[i]))
      }
      if (files.length > 0) root._openFiles(files)
      return
    }
    if (root._denyRestrictedFolder(selected[0])) return
    if (selected[0].isDir === true) {
      root._navigate(selected[0].path, true)
      return
    }
    if (root._promptExecutable(selected[0], false)) return
    root._openFiles([root._rowIdentity(selected[0])])
  }

  // An executable file needs an explicit choice before it runs. A script or
  // other readable file can be inspected as text or run; an ELF binary shows
  // its warning and can still be run or closed. Both cases show the warning
  // text.
  function _executableKind(row, split) {
    if (!row || row.isDir === true || row.broken === true) return ""
    if (row.executable !== true || row.kind === "device") return ""
    if (split ? root.splitRootBrowseActive : root.rootBrowseActive) return ""
    const path = String(row.path ?? "")
    if (path === "" || path.charAt(0) !== "/" || root._isRemoteUri(path)) return ""
    if (row.kind === "binary") return "binary"
    if (row.readable === true || row.kind === "script") return "script"
    return "binary"
  }

  function _runExecutableTarget(target) {
    if (target === null || target === undefined) return
    root._request("execute", { path: target }, function() {}, error => {
      root._showNotice(String(error.message ?? "Could not execute the file"), true)
    })
  }

  function _promptExecutable(row, split) {
    const kind = root._executableKind(row, split)
    if (kind === "") return false
    const binary = kind === "binary"
    // The warning popup is optional. With it off, activation runs the file
    // directly, the same action as the prompt's Execute button.
    if (root.prefs.executableWarning === false) {
      root._runExecutableTarget(root._identityArg(row))
      return true
    }
    root.prompt = {
      kind: "executable",
      binary: binary,
      title: binary ? "Executable binary" : "Executable file",
      message: binary
        ? "Warning: this is an executable binary. Running it can change or damage your computer."
        : "Warning: this file is executable. Running it can change or damage your computer. Open it as text to check its contents first.",
      input: false,
      accept: binary ? "Close" : "Cancel",
      target: root._identityArg(row),
      path: String(row.path ?? ""),
      split: split === true
    }
    root.promptOpen = true
    return true
  }

  function _openExecutableAsText() {
    if (!root.promptOpen || root.prompt.kind !== "executable"
        || root.prompt.binary === true) return
    const target = root.prompt.target
    root._closePrompt()
    if (target === null || target === undefined) return
    root._request("openWith", { paths: [target],
      appId: "org.vibranium.TextEditor.desktop" }, function() {}, error => {
        root._showNotice(String(error.message ?? "Could not open the file as text"), true)
      })
  }

  function _executeExecutable() {
    if (!root.promptOpen || root.prompt.kind !== "executable") return
    const target = root.prompt.target
    root._closePrompt()
    root._runExecutableTarget(target)
  }

  function _openFiles(paths) {
    for (let i = 0; i < paths.length; i++) {
      root._request("open", { path: paths[i] }, function() {}, error => {
        root._showNotice(error.message ?? "Could not open the file", true)
      })
    }
  }

  // ------------------------------------------------------------------- search

  // One toggle for both query modes. Asking for the mode already open closes
  // the bar; asking for the other mode switches in place (cancelling a running
  // walk) so Search and Filter share the field without two independent bars.
  function _toggleSearch(mode) {
    const wanted = mode === "filter" ? "filter" : "search"
    root.pathEditing = false
    if (root.splitFocused) {
      if (root.splitSearchOpen && root.splitQueryMode === wanted) {
        root._closeSplitSearch(true)
        return
      }
      if (!root.splitOpen || root.splitDir === "") return
      if (root.splitSearchOpen && root.splitSearching)
        root._request("cancelRead", { replaceKey: "splitSearch" })
      root.splitQueryMode = wanted
      root.splitSearchOpen = true
      root.splitSearchQuery = ""
      root.splitSearchEntries = []
      root.splitSearching = false
      root.splitSearchTruncated = false
      ++root._splitSearchGen
      root._rebuildSplit()
      root._pruneSplitSelection()
      Qt.callLater(function() { splitSearchField.grabFocus() })
      return
    }
    if (root.trashOpen) {
      root._showNotice("Search runs in a folder; open one first")
      return
    }
    if (root.searchOpen && root.queryMode === wanted) {
      root._closeSearch(true)
      return
    }
    if (root.searchOpen && root.searching)
      root._request("cancelRead", { replaceKey: "search" })
    root.queryMode = wanted
    root.searchOpen = true
    root.searchQuery = ""
    root.searchEntries = []
    root.searching = false
    root.searchTruncated = false
    ++root._searchGen
    root._rebuild()
    root._pruneSelection()
    Qt.callLater(function() { searchField.grabFocus() })
  }

  function _closeSearch(restoreFocus) {
    if (!root.searchOpen) return
    searchTimer.stop()
    ++root._searchGen
    if (root.searching) root._request("cancelRead", { replaceKey: "search" })
    root.searchOpen = false
    root.searchQuery = ""
    root.searchEntries = []
    root.searching = false
    root.searchTruncated = false
    root._rebuild()
    root._pruneSelection()
    if (restoreFocus === true) Qt.callLater(root._focusView)
  }

  function _closeSplitSearch(restoreFocus) {
    if (!root.splitSearchOpen) return
    splitSearchTimer.stop()
    ++root._splitSearchGen
    if (root.splitSearching)
      root._request("cancelRead", { replaceKey: "splitSearch" })
    root.splitSearchOpen = false
    root.splitSearchQuery = ""
    root.splitSearchEntries = []
    root.splitSearching = false
    root.splitSearchTruncated = false
    root._rebuildSplit()
    root._pruneSplitSelection()
    if (restoreFocus === true) Qt.callLater(root._focusView)
  }

  function _searchNavKey(key, modifiers, splitPane) {
    // The field's own pane owns the step, even if the other pane still holds
    // the active-pane flag from a previous click.
    if (splitPane === true) root._focusPane("split")
    else if (splitPane === false) root._focusPane("main")
    if (key === Qt.Key_Down) root._step(1, modifiers)
    else if (key === Qt.Key_Up) root._step(-1, modifiers)
    else if (key === Qt.Key_Tab || key === Qt.Key_Backtab)
      root._focusView()
  }

  // A batch of hits arrives while the walk is still running. Merging it into
  // the ordered result keeps delegate identity stable and lets the view paint
  // the first match without waiting for the full traversal.
  function _applySearchBatch(batch, split) {
    if (!Array.isArray(batch) || batch.length === 0) return
    const order = root._listingOrder(split)
    if (split) {
      root.splitSearchEntries = FilePickerModel.mergeRows(root.splitSearchEntries, batch,
        order.key, order.descending, order.options)
      root._rebuildSplit({ signature: order.signature })
    } else {
      root.searchEntries = FilePickerModel.mergeRows(root.searchEntries, batch,
        order.key, order.descending, order.options)
      root._rebuild({ signature: order.signature })
    }
  }

  function _editQuery(text, split) {
    if (split) root.splitSearchQuery = text
    else root.searchQuery = text
    if (text.trim() === "" || (split ? root.splitQueryMode : root.queryMode) === "filter") {
      root._runSearch(split ? "split" : "main")
      return
    }
    // Retire the walk at the edit edge, including the debounce interval.
    if (split ? root.splitSearching : root.searching) {
      if (split) {
        ++root._splitSearchGen
        root.splitSearching = false
      } else {
        ++root._searchGen
        root.searching = false
      }
      root._request("cancelRead", { replaceKey: split ? "splitSearch" : "search" })
    }
    const timer = split ? splitSearchTimer : searchTimer
    timer.restart()
  }

  function _runSearch(pane) {
    const split = pane === "split"
    const timer = split ? splitSearchTimer : searchTimer
    timer.stop()
    if (split ? !root.splitSearchOpen : !root.searchOpen) return
    const query = String(split ? root.splitSearchQuery : root.searchQuery).trim()
    if (split) ++root._splitSearchGen
    else ++root._searchGen
    const generation = split ? root._splitSearchGen : root._searchGen
    if (split) root.splitSearchTruncated = false
    else root.searchTruncated = false
    if (query === "") {
      if (split ? root.splitSearching : root.searching)
        root._request("cancelRead", {
          replaceKey: split ? "splitSearch" : "search"
        })
      if (split) {
        root.splitSearchEntries = []
        root.splitSearching = false
        root._rebuildSplit()
        root._pruneSplitSelection()
      } else {
        root.searchEntries = []
        root.searching = false
        root._rebuild()
        root._pruneSelection()
      }
      return
    }
    // Filtering is synchronous over the already-loaded directory rows: no
    // walk, no request, no debounce. Search keeps the streaming walk below.
    if ((split ? root.splitQueryMode : root.queryMode) === "filter") {
      if (split) {
        root.splitSearchEntries = []
        root.splitSearching = false
        root._rebuildSplit()
        root._pruneSplitSelection()
      } else {
        root.searchEntries = []
        root.searching = false
        root._rebuild()
        root._pruneSelection()
      }
      return
    }
    // This walk owns a fresh result set. Keeping the previous query's rows
    // would merge unrelated hits into its first batch and leave stale results
    // on screen after the user has already typed a different query.
    if (split) {
      root.splitSearchEntries = []
      root._rebuildSplit()
      root._pruneSplitSelection()
    } else {
      root.searchEntries = []
      root._rebuild()
      root._pruneSelection()
    }
    if (split) root.splitSearching = true
    else root.searching = true
    root._request("search", {
      replaceKey: split ? "splitSearch" : "search",
      root: split ? root.splitDir : root.dir,
      query: query,
      // The backend walks only what the pane's hidden-file setting allows.
      // The result rows are still filtered locally as a consistency guard for
      // an in-flight batch, but negative hidden traversal is not performed.
      showHidden: split ? root.splitShowHidden : root.prefs.showHidden === true,
      stream: true,
      limit: 800
    }, result => {
      if (generation !== (split ? root._splitSearchGen : root._searchGen)
          || !(split ? root.splitSearchOpen : root.searchOpen)) return
      if (split) {
        if (result.streamed !== true)
          root.splitSearchEntries = Array.isArray(result.entries) ? result.entries : []
        root.splitSearchTruncated = result.truncated === true
        root.splitSearching = false
        root._rebuildSplit()
        root._pruneSplitSelection()
      } else {
        if (result.streamed !== true)
          root.searchEntries = Array.isArray(result.entries) ? result.entries : []
        root.searchTruncated = result.truncated === true
        root.searching = false
        root._rebuild()
        root._pruneSelection()
      }
    }, error => {
      if (generation !== (split ? root._splitSearchGen : root._searchGen)) return
      if (split) root.splitSearching = false
      else root.searching = false
      root._showNotice(error.message ?? "Search failed", true)
    }, payload => {
      if (generation !== (split ? root._splitSearchGen : root._searchGen)
          || !(split ? root.splitSearchOpen : root.searchOpen)) return
      if (payload.event === "entries") root._applySearchBatch(payload.entries, split)
    })
  }

  // --------------------------------------------------------------- clipboard

  function _shellQuote(value) {
    return "'" + String(value).replace(/'/g, "'\\''") + "'"
  }

  // A copied path is meant to be pasted into a shell, so the clipboard carries
  // one quoted argument instead of bare text. The quoting rule is the same one
  // used for every other shell boundary in this window.
  function _absolutePathForClipboard(path) {
    return root._shellQuote(String(path ?? ""))
  }

  // Internal Cut/Copy still drives Paste, but a file manager also has to put
  // a real file offer on the clipboard so other applications paste the
  // selected files. VbHost builds the text/uri-list payload in process.
  function _offerFilesToSystemClipboard(paths) {
    const result = VbHost.setClipboardUris(paths)
    if (!result || result.ok !== true)
      root._showNotice("Could not copy files to the clipboard", true)
  }

  function _copySelection(cut) {
    if (root.splitFocused) {
      root._splitCopySelection(cut)
      return
    }
    if (root.trashOpen) {
      root._showNotice("Restore an entry before copying it")
      return
    }
    if (root.selectedPaths.length === 0) return
    root.clipboardPaths = root.selectedPaths.slice()
    root.clipboardKeys = root._selectionIdentities(false)
    root.clipboardCut = cut
    // Root browsing uses a private GVfs path that another application cannot
    // open; the internal clipboard still works for Paste inside that view.
    if (!root.rootBrowseActive)
      root._offerFilesToSystemClipboard(root.clipboardPaths)
  }

  // In tree mode the pane still lists its root folder after a branch is opened.
  // Paste targets the most recently opened branch that is still expanded, so
  // opening a folder in the tree behaves like entering it for transfers. A
  // single selected folder covers a folder whose branch was collapsed or whose
  // row was chosen directly.
  function _treePasteTarget(split) {
    const targetSplit = split === true
    if (!(targetSplit ? root.splitTreeActive : root.treeActive)) return null
    const base = targetSplit ? root.splitDir : root.dir
    const expanded = root._treeExpandedFor(targetSplit)
    const paths = Object.keys(expanded)
    for (let i = paths.length - 1; i >= 0; i--) {
      if (expanded[paths[i]] !== true) continue
      const path = String(paths[i] ?? "")
      if (path === "" || path === base) continue
      const row = root._rowForPathIn(path, targetSplit)
      if (row && row.isDir === true) return row
    }
    const selected = targetSplit ? root.splitSelectedRows : root._selectedRows
    if (selected.length !== 1) return null
    const row = selected[0]
    if (!row || row.isDir !== true) return null
    const path = String(row.path ?? "")
    if (path === "" || path === base) return null
    return row
  }

  function _paste() {
    if (root.splitFocused) {
      root._splitPaste()
      return
    }
    if (root.trashOpen) {
      root._showNotice("Paste is not available in the Trash")
      return
    }
    const targetRow = root._treePasteTarget(false)
    const destination = targetRow ? String(targetRow.path ?? "") : root.dir
    if (!root.canPaste || destination === "") return
    if (targetRow) {
      if (targetRow.writable === false) {
        root._showNotice("This folder is read-only", true)
        return
      }
    } else if (!root.canCreateHere) {
      root._showNotice(root.createBlockReason, true)
      return
    }
    const sources = (root.clipboardKeys.length > 0
      ? root.clipboardKeys : root.clipboardPaths).slice()
    const cut = root.clipboardCut
    // Root browsing paths live behind a private GVfs mount; another target
    // name or an overwrite there is still handled by the admin copy path.
    if (root.rootBrowseActive) {
      root._runTransfer(sources, destination, cut)
      return
    }
    root._request("conflicts", {
      sources: sources,
      destination: destination
    }, result => {
      const conflicts = Array.isArray(result.conflicts) ? result.conflicts : []
      if (conflicts.length === 0) {
        root._runTransfer(sources, destination, cut)
        return
      }
      root._showPasteConflict(sources, destination, cut, conflicts)
    }, error => {
      root._showNotice(error.message ?? "Could not check the destination", true)
    })
  }

  function _splitFileName(name) {
    const text = String(name ?? "")
    const dot = text.lastIndexOf(".")
    if (dot <= 0 || dot >= text.length - 1) return { base: text, extension: "" }
    return { base: text.substring(0, dot), extension: text.substring(dot) }
  }

  function _conflictIcon(conflict) {
    if (conflict?.isDir === true) return "file-folder"
    const guessed = FileIcons.extIconName(String(conflict?.name ?? ""))
    return guessed !== "" ? guessed : "file"
  }

  function _showPasteConflict(sources, destination, cut, conflicts) {
    const queue = conflicts.slice()
    const overwritePaths = []
    const skipPaths = []
    const renames = {}
    const identifier = item => String(item?.pathKey || item?.path || "")
    const ask = () => {
      const current = queue.shift()
      if (!current) {
        root._runTransfer(sources, destination, cut, false, {
          overwritePaths: overwritePaths,
          skipPaths: skipPaths,
          renames: renames
        })
        return
      }
      const currentIsDir = current.isDir === true
      const sameType = item => (item?.isDir === true) === currentIsDir
      const multiple = queue.length > 0
      const skip = () => {
        const key = identifier(current)
        if (key !== "" && skipPaths.indexOf(key) < 0) skipPaths.push(key)
        ask()
      }
      root._showFileConflict([current], destination,
        (overwrite, name, overwriteAll) => {
          const key = identifier(current)
          if (overwriteAll === true) {
            const all = [current].concat(queue.filter(sameType))
            for (const item of all) {
              const id = identifier(item)
              if (id !== "" && overwritePaths.indexOf(id) < 0) overwritePaths.push(id)
            }
            for (let i = queue.length - 1; i >= 0; i--) {
              if (sameType(queue[i])) queue.splice(i, 1)
            }
          } else if (overwrite) {
            if (key !== "" && overwritePaths.indexOf(key) < 0) overwritePaths.push(key)
          } else if (key !== "") {
            renames[key] = name
          }
          ask()
        }, undefined, currentIsDir, multiple, skip)
    }
    ask()
  }

  function _showFileConflict(conflicts, destination, resolve, discard, replacesFolders,
                             overwriteAll, skip) {
    const first = conflicts[0]
    if (!first) return
    if (root.promptOpen) root._closePrompt()
    const suffix = String(first.suffix ?? "")
    const base = first.isDir === true ? first.name
      : suffix !== "" && first.name.toLowerCase().endsWith(suffix.toLowerCase())
        ? first.name.slice(0, -suffix.length) : root._splitFileName(first.name).base
    const allowOverwrite = conflicts.every(item => item.overwriteAllowed !== false
      && (item.path === undefined || item.path !== item.target))
    const allowOverwriteAll = allowOverwrite && overwriteAll === true
    const accent = String(Ui.solid("accent")).replace(/"/g, "")
    const single = conflicts.length === 1
    const folderWarning = replacesFolders && allowOverwrite
      && conflicts.some(item => item.isDir === true)
      ? "Overwrite replaces existing folders and their contents." : ""
    const message = single ? folderWarning
      : "Rename adds numbers to the other " + (conflicts.length - 1) + " conflicting names."
        + (folderWarning !== "" ? " " + folderWarning : "")
    root._fileConflict = { resolve: resolve, discard: discard, skip: skip }
    root.prompt = {
      kind: "fileConflict",
      title: single
        ? '<font color="' + accent + '">' + Listing.escapeHtml(first.name)
          + '</font> Already Exists'
        : "These Files Already Exist",
      titleFormat: single ? "rich" : "plain",
      message: message,
      messageFormat: "rich",
      input: true,
      icon: root._conflictIcon(first),
      allowOverwrite: allowOverwrite,
      allowOverwriteAll: allowOverwriteAll,
      allowSkip: typeof skip === "function",
      placeholder: "New name",
      accept: "Rename"
    }
    root.promptValue = first.name
    root.promptOpen = true
    Qt.callLater(function() {
      if (!root.promptOpen || root._fileConflict?.resolve !== resolve) return
      promptField.grabFocus()
      promptField.input.select(0, base.length)
    })
  }

  function _resolveFileConflict(overwrite, overwriteAll) {
    const conflict = root._fileConflict
    if (!conflict || (overwrite && !root.prompt.allowOverwrite)) return
    if (overwriteAll === true && root.prompt.allowOverwriteAll !== true) return
    const name = root.promptValue.trim()
    if (!overwrite && !root._validConflictName(name)) return
    root._fileConflict = null
    root._closePrompt()
    conflict.resolve(overwrite, name, overwriteAll === true)
  }

  function _skipFileConflict() {
    const conflict = root._fileConflict
    if (!conflict || root.prompt.allowSkip !== true || typeof conflict.skip !== "function") return
    root._fileConflict = null
    root._closePrompt()
    conflict.skip()
  }

  function _validConflictName(value) {
    const name = value.trim()
    return name !== "" && name !== "." && name !== ".." && !/[\/\x00]/.test(name)
  }

  function _operationTitle(task) {
    if (task?.cancelling) return task.slot === "archive" ? "Cancelling…" : "Cancelling..."
    if (root._operationTitleRich(task)) return "Compressing <font color=\""
      + String(Ui.solid("accent")) + "\">" + Listing.escapeHtml(String(task.archiveName))
      + "</font>"
    if (task?.phase === "preparing") return "Preparing…"
    return task?.label ?? ""
  }

  // Only the running compression title carries markup; a settled card falls
  // back to its plain result label, which must never be parsed as HTML.
  function _operationTitleRich(task) {
    return task?.running === true && task?.kind === "archiveCompress"
      && String(task?.archiveName ?? "") !== ""
  }

  function _operationFraction(task) {
    const total = Number(task?.progress?.total) || 0
    if (total <= 0) return -1
    if (!task.running && !task.cancelled && (!task.failed || task.keepSummary)) return 1
    return Math.max(0, Math.min(1, (Number(task.progress.done) || 0) / total))
  }

  function _operationStats(task) {
    const progress = task?.progress
    const showCounts = task?.running || (task?.cancelled && task.slot === "files")
    if (!showCounts || !progress || task.hideCounts) return ""
    const parts = []
    if (task.running && progress.bytesPerSecond > 0)
      parts.push(FilePickerModel.formatSize(progress.bytesPerSecond) + "/s")
    for (const [done, total, name] of [
      [progress.filesDone, progress.filesTotal, "file"],
      [progress.foldersDone, progress.foldersTotal, "folder"]
    ]) {
      if (total > 0) parts.push(done + "/" + total + " " + name + "s")
      else if (task.unknownCounts) parts.push(done + " " + name + (done === 1 ? "" : "s"))
    }
    if (parts.length === 0 && progress.total > 0 && task.slot === "files")
      parts.push(progress.done + "/" + progress.total + " items")
    return parts.join(" • ")
  }

  function _operationSummary(task) {
    if (!task || (task.failed && !task.keepSummary)) return ""
    const summary = task.summaryText ?? root._operationSummaryLine(task, "")
    if (!task.hideCounts) return summary
    return summary.split(" • ").filter(part => !/^\d[\d,]*\s+(?:files?|folders?)$/.test(part.trim())).join(" • ")
  }

  function _operationSummaryLine(result, fallbackLabel) {
    const summary = result?.summary && typeof result.summary === "object" ? result.summary : {}
    const files = Number(summary.files)
    const folders = Number(summary.folders)
    const bytes = Number(summary.bytes)
    const duration = Number(summary.durationMs)
    const rate = Number(summary.averageBytesPerSecond)
    const parts = []
    // A failed root operation has no successful counts. Printing "0 files •
    // 0 folders" on the error only adds noise; counts appear once at least
    // one file or folder was actually handled.
    if (Number.isFinite(files) && files > 0) parts.push(files + (files === 1 ? " file" : " files"))
    if (Number.isFinite(folders) && folders > 0) parts.push(folders + (folders === 1 ? " folder" : " folders"))
    if (Number.isFinite(bytes) && bytes > 0) parts.push(FilePickerModel.formatSize(bytes))
    if (Number.isFinite(duration) && duration > 0) parts.push((duration / 1000).toFixed(1) + " s")
    if (Number.isFinite(rate) && rate > 0) parts.push(FilePickerModel.formatSize(rate) + "/s avg")
    return parts.length > 0 ? parts.join(" • ") : String(fallbackLabel ?? "")
  }

  // Counts are the one part of an operation notice that changes value. Keep
  // the plain strings above for tests and copy, and build the displayed form
  // here so the amount, never the whole sentence, carries the accent.
  function _accentCounts(text) {
    const raw = String(text ?? "")
    if (raw === "") return ""
    const accent = String(Ui.solid("accent")).replace(/"/g, "")
    return raw.replace(/(\d[\d,]*(?:\/\d[\d,]*)?)(\s+(?:files?|folders?)\b)/g,
      '<font color="' + accent + '">$1</font>$2')
  }

  // The result formatter owns the copy, move and trash wording. Selection,
  // history and reload work stay in the caller's completion callback.
  function _runFileOperation(command, args, spec, applyResult) {
    const notice = spec ? Object.assign({ slot: "files", cancellable: true }, spec) : null
    root._mutate(command, args, result => {
      const failed = Array.isArray(result.failed) ? result.failed : []
      const cancelled = result.cancelled === true
      applyResult(result, !cancelled && failed.length === 0, failed)
      if (!spec) return null
      if (cancelled)
        return { label: spec.cancelledLabel, cancelled: true, summary: result.summary }
      if (failed.length > 0)
        return Object.assign({ failed: true }, spec.failure(result, failed))
      return { label: spec.success(result), summary: result.summary }
    }, error => {
      if (!spec) {
        if (error.code !== "cancelled")
          root._showNotice(error.message ?? "Could not duplicate the entry", true)
        return null
      }
      return error.code === "cancelled" ? { label: spec.cancelledLabel, cancelled: true }
        : { label: error.message ?? spec.error, failed: true }
    }, notice)
  }

  function _reloadPaneViews() {
    root._reload()
    if (root.splitOpen && root.splitDir !== "")
      root._loadSplitDir(root.splitDir, false)
  }

  function _archiveEntries(selected, elevated) {
    if (selected.length === 0 || elevated) return []
    const capabilities = FileManagerBackend.archiveCapabilities
    const local = selected.every(row => String(row.path ?? "").startsWith("/"))
    if (!local) return []
    const idle = !FileManagerBackend.archiveBusy
    // A folder the user cannot list or traverse (the usual /root, /efi case)
    // would fail inside the archive walk, so the entry is refused up front
    // instead of succeeding as a menu row and failing as a notice. Files
    // need the same read bit: libarchive cannot open them either.
    const readable = selected.every(row => row.isDir === true
      ? row.readable === true && row.executable === true
      : row.readable === true)
    // The archive lands in the pane directory, so compression is a
    // creation there and reads the same capability as New Folder.
    const destinationWritable = root.splitFocused
      ? root.splitDirWritable : root.dirWritable
    const canCompress = idle && capabilities !== null && readable && destinationWritable
      && selected.every(row => (row.isRegular === true || row.isDir === true)
        && row.kind !== "device" && row.broken !== true)
    const entries = [
      { separator: true },
      { label: "Compress", icon: "file-archive", payload: "archiveCompress",
        enabled: !!canCompress,
        disabledTip: destinationWritable ? ""
          : (root.splitFocused ? root.splitCreateBlockReason : root.createBlockReason) }
    ]
    const row = selected[0]
    if (selected.length === 1 && row.kind === "archive" && row.isDir !== true) {
      entries.push({
        label: "Extract", icon: "download", payload: "archiveExtract",
        enabled: idle && capabilities?.extract === true && row.isRegular === true && row.isSymlink !== true,
        children: [
          root._extractHereEntry,
          { label: "Extract to…", icon: "folder-input", payload: "archiveExtractTo" },
          root._extractTrashEntry
        ]
      })
    }
    return entries
  }

  function _checkExtractHere() {
    const extract = root._menuEntries.find(entry => entry.payload === "archiveExtract")
    if (extract?.enabled !== true) return
    const target = root._menuTarget
    const destination = FilePickerModel.parentPath(target.rows[0].path)
    root._request("archiveAccess", { destination: destination, replaceKey: "archive-menu-access" }, () => {
      if (!root.menuOpen || root._menuTarget !== target || FileManagerBackend.archiveBusy) return
      root._extractHereAllowed = true
    })
  }

  function _activateArchiveEntry(payload, target) {
    if (FileManagerBackend.archiveBusy || !target.rows?.length) return
    const row = target.rows[0]
    if (payload === "archiveCompress") {
      archiveDialog.open({
        command: "archiveCompress",
        sources: target.rows.map(entry => String(entry.path)),
        destination: target.pane === "split" ? root.splitDir : root.dir,
        name: target.rows.length !== 1 ? "Archive"
          : row.isDir === true ? String(row.name) : FilePickerModel.nameWithoutExtension(row.name)
      })
      return
    }
    const trash = payload === "archiveExtractTrash"
    const spec = {
      command: "archiveExtract", path: String(row.path), destination: FilePickerModel.parentPath(row.path)
    }
    if (trash) spec.trashSource = true
    if (payload === "archiveExtractHere" || trash)
      root._runArchive(spec, { path: spec.path, destination: spec.destination })
    else
      archiveDialog.open(spec)
  }

  function _runArchive(spec, args) {
    const request = Object.assign({}, args)
    if (spec?.trashSource === true) request.trashSource = true
    FileManagerBackend.startArchive(spec, request, root._windowKey)
  }

  function _openArchiveConflict() {
    const conflict = root.archiveTask?.conflict
    if (!conflict || root.modalActive) return
    root._showFileConflict(conflict.entries, conflict.destination,
      (overwrite, name) => {
        if (root.archiveTask?.conflict === conflict) FileManagerBackend.resolveArchiveConflict(overwrite, name)
      },
      () => {
        if (root.archiveTask?.conflict === conflict) FileManagerBackend.discardArchiveConflict()
      }, conflict.token !== "")
  }

  function _openArchiveRetry() {
    const task = root.archiveTask
    if (!task?.retry) return
    archiveDialog.open(task.retry, task.retryMessage)
    FileManagerBackend.dismissOperationNotice("archive", root._windowKey)
  }

  function _runTransfer(sources, destination, cut, quiet, options) {
    // Callers pass selection identities; history and the UI still speak in
    // display paths. Every backend source carries its keyed form.
    const sourceIds = Array.isArray(sources) ? sources.slice() : []
    const sourcePaths = sourceIds.map(identity => root._pathForIdentity(identity))
    if (sources.length === 0) return
    const silent = quiet === true
    const settings = options ?? {}
    const overwritePaths = Array.isArray(settings.overwritePaths)
      ? settings.overwritePaths.filter(item => typeof item === "string" && item !== "")
      : []
    const skipPaths = Array.isArray(settings.skipPaths)
      ? settings.skipPaths.filter(item => typeof item === "string" && item !== "")
      : []
    const historyAllowed = settings.overwrite !== true && overwritePaths.length === 0
      && Object.keys(settings.renames ?? {}).length === 0
    const kind = cut ? "move" : "copy"
    const count = sources.length + (sources.length === 1 ? " item" : " items")
    const args = {
      sources: sourceIds.map(identity => root._keyedArg(identity)),
      destination: destination, cut: cut
    }
    if (settings.overwrite === true) args.overwrite = true
    if (overwritePaths.length > 0) args.overwritePaths = overwritePaths
    if (skipPaths.length > 0) args.skipPaths = skipPaths
    if (settings.renames && typeof settings.renames === "object") args.renames = settings.renames
    // Every transfer carries notification metadata. A duplicate still skips
    // history and target selection, but the backend's policy, not the caller's
    // quiet flag, decides whether it ever becomes visible.
    const gerund = silent ? "Duplicating" : cut ? "Moving" : "Copying"
    const past = silent ? "Duplicated" : cut ? "Moved" : "Copied"
    root._runFileOperation(kind, args, {
      kind: kind, label: gerund + " " + count,
      cancelledLabel: silent ? "Duplicate cancelled"
        : cut ? "Move cancelled" : "Copy cancelled",
      error: "The operation failed",
      success: () => past + " " + count,
      failure: (result, failed) => ({
        label: failed.length + (failed.length === 1 ? " item failed" : " items failed")
          + (failed[0]?.message ? ": " + failed[0].message : "")
      })
    }, (result, ok, failed) => {
      const targets = Array.isArray(result.targets) ? result.targets : []
      if (ok || (silent && failed.length === 0)) {
        if (cut && !silent) {
          root.clipboardPaths = []
          root.clipboardKeys = []
        }
        if (targets.length > 0) root._selectTransferTargets(targets, destination)
      }
      if (ok && historyAllowed)
        root._recordTransferHistory(sourcePaths, destination, cut, targets)
      root._reloadPaneViews()
      root._refreshSearchWalks()
    })
  }

  function _trashSelection() {
    if (root.splitFocused) {
      root._trashSplitSelection()
      return
    }
    if (root.rootBrowseActive || root._isRemoteUri(root.dir)) {
      root._confirmDelete()
      return
    }
    if (root.trashOpen) {
      root._confirmDelete()
      return
    }
    root._removeSelection("trash", false)
  }

  function _deleteSelection() {
    root._removeSelection("delete", false)
  }

  function _removeSelection(command, split) {
    const identities = root._selectionIdentities(split)
    if (identities.length === 0) return
    // The keyboard path obeys the same parent capability as the menu:
    // trashing from a read-only folder is refused here with the
    // backend's reason instead of failing mid-operation.
    const block = root._paneEntryWriteBlock(split)
    if (block !== "") {
      root._showNotice(block, true)
      return
    }
    const paths = identities.map(identity => root._pathForIdentity(identity))
    const trash = command === "trash"
    const count = identities.length + (identities.length === 1 ? " item" : " items")
    root._runFileOperation(command, { paths: identities }, {
      kind: command, label: trash ? "Moving to Trash" : "Deleting " + count,
      hideCounts: !trash,
      cancelledLabel: trash ? "Trash cancelled" : "Delete cancelled",
      error: trash ? "Could not move to the Trash" : "The delete failed",
      success: () => trash ? "Moved " + count + " to the Trash" : "Deleted " + count,
      failure: (result, failed) => ({
        label: failed.length + (trash ? " item(s) could not be trashed" : " item(s) could not be deleted")
      })
    }, (result, ok) => {
      // Remove the successful rows from the search results immediately; a
      // recursive search shows subfolders the directory watcher never patches.
      // A cancelled batch does not report which entries succeeded, so restart
      // the active walks instead of guessing.
      if (result?.cancelled !== true) {
        const failed = Array.isArray(result?.failed) ? result.failed : []
        const failedIds = new Set()
        for (const item of failed) {
          if (item?.pathKey) failedIds.add(String(item.pathKey))
          if (item?.path) failedIds.add(String(item.path))
        }
        const removed = identities.filter(identity =>
          !failedIds.has(String(identity))
          && !failedIds.has(root._pathForIdentity(identity)))
        root._dropSearchRows(removed.map(String))
      } else {
        root._refreshSearchWalks()
      }
      if (ok) {
        if (split) root._clearSplitSelection()
        else root._clearSelection()
        if (trash) root._recordTrashHistory(paths, result.trashed)
      }
      if (split) root._reloadPaneViews()
      else root._reload()
    })
  }

  // Shred is for local regular files only. A selection that includes a folder,
  // a device, a symlink or a broken entry does not get the entry at all:
  // the menu is shorter rather than showing a dimmed action the backend would
  // refuse. Remote locations, Trash and root browsing are out of scope too.
  function _shredAllowed(rows, split) {
    if (!Array.isArray(rows) || rows.length === 0) return false
    if (root.trashOpen) return false
    if (split ? root.splitRootBrowseActive : root.rootBrowseActive) return false
    const dir = split ? root.splitDir : root.dir
    if (dir === "" || root._isRemoteUri(dir)) return false
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]
      if (!row || row.isDir === true || row.isRegular !== true
          || row.kind === "device" || row.broken === true)
        return false
      const path = String(row.path ?? "")
      if (path === "" || path.charAt(0) !== "/" || root._isRemoteUri(path))
        return false
    }
    return true
  }

  function _shredOpen(split) {
    const selected = split ? root.splitSelectedRows : root._selectedRows
    if (!root._shredAllowed(selected, split)) return false
    const identities = root._selectionIdentities(split)
    if (identities.length === 0) return false
    root._shredPane = split ? "split" : "main"
    shredDialog.open({
      targets: identities,
      names: selected.map(row => String(row?.name ?? row?.path ?? "")),
      pane: split ? "split" : "main",
      options: root.controller.app.prefs.shredOptions ?? null
    })
    return true
  }

  function _shredSelection(targets, options) {
    if (!Array.isArray(targets) || targets.length === 0) return
    const split = root._shredPane === "split"
    const count = targets.length + (targets.length === 1 ? " file" : " files")
    const args = Object.assign({ paths: targets }, options)
    root._runFileOperation("shred", args, {
      kind: "shred", label: "Shredding " + count,
      hideCounts: false,
      cancelledLabel: "Shred cancelled",
      error: "The shred failed",
      success: () => "Shredded " + count,
      failure: (result, failed) => ({
        label: failed.length + (failed.length === 1
          ? " file could not be shredded" : " files could not be shredded")
      })
    }, (result, ok) => {
      if (result?.cancelled !== true) {
        const failed = Array.isArray(result?.failed) ? result.failed : []
        const failedIds = new Set()
        for (const item of failed) {
          if (item?.pathKey) failedIds.add(String(item.pathKey))
          if (item?.path) failedIds.add(String(item.path))
        }
        const removed = []
        const shredded = Array.isArray(result?.shredded) ? result.shredded : []
        for (const value of shredded) {
          if (!failedIds.has(String(value))) removed.push(String(value))
        }
        for (const target of targets) {
          const text = String(target ?? "")
          if (!failedIds.has(text)
              && !failedIds.has(root._pathForIdentity(text)))
            removed.push(text)
        }
        if (removed.length > 0) root._dropSearchRows(removed)
      } else {
        root._refreshSearchWalks()
      }
      if (ok) {
        if (split) root._clearSplitSelection()
        else root._clearSelection()
      }
      if (split) root._reloadPaneViews()
      else root._reload()
    })
  }

  // ---------------------------------------------------------------- templates

  function _refreshTemplates() {
    const generation = ++root._templatesGen
    root._request("templates", {}, result => {
      if (generation !== root._templatesGen) return
      const received = Array.isArray(result?.templates) ? result.templates : []
      const list = []
      for (let i = 0; i < received.length; i++) {
        const item = received[i]
        if (!item || typeof item !== "object") continue
        const source = String(item.source ?? "")
        if (source === "" || source.charAt(0) !== "/") continue
        list.push({
          name: String(item.name ?? ""),
          comment: String(item.comment ?? ""),
          icon: String(item.icon ?? ""),
          source: source,
          group: String(item.group ?? ""),
          suggestedName: String(item.suggestedName ?? item.name ?? ""),
          isDir: item.isDir === true
        })
      }
      root.templates = list
      root._templatesLoaded = true
      root._syncTemplateMenu()
    }, error => {
      if (generation !== root._templatesGen) return
      root.templates = []
      root._templatesLoaded = true
      root._syncTemplateMenu()
    })
  }

  function _syncTemplateMenu() {
    if (!root.menuOpen || root._menuTarget === null) return
    const kind = String(root._menuTarget.kind ?? "")
    if (kind === "empty" && !root.trashOpen) root._menuEntries = root._emptyMenuEntries()
    else if (kind === "splitEmpty") root._menuEntries = root._splitEmptyMenuEntries()
  }

  function _templateIconSource(entry) {
    const fallback = entry?.isDir === true ? "file-folder"
      : (FileIcons.extIconName(String(entry?.suggestedName ?? entry?.name ?? "")) || "file")
    const icon = String(entry?.icon ?? "").trim()
    if (icon !== "") {
      const resolved = AppIcons.url(icon, fallback)
      if (resolved !== "") return resolved
    }
    return Icons.url(fallback)
  }

  function _templateLeafEntry(entry, split, writable, blockReason) {
    return {
      label: String(entry?.name ?? ""),
      iconSource: root._templateIconSource(entry),
      payload: split ? "splitTemplate" : "template",
      templateSource: String(entry?.source ?? ""),
      templateName: String(entry?.name ?? ""),
      templateComment: String(entry?.comment ?? ""),
      templateSuggestedName: String(entry?.suggestedName ?? entry?.name ?? ""),
      enabled: writable,
      disabledTip: writable ? "" : blockReason
    }
  }

  // Templates arrive sorted by group then name. Each nested group becomes a
  // folder cascade in the same ContextMenu record shape the Create menu uses.
  function _templateMenuBranch(list, group, split, writable, blockReason, depth) {
    if (depth > 32) return []
    const out = []
    const subgroups = []
    const seen = {}
    const prefix = group === "" ? "" : group + "/"
    for (let i = 0; i < list.length; i++) {
      const entry = list[i]
      const entryGroup = String(entry?.group ?? "").replace(/^\/+|\/+$/g, "")
      if (entryGroup === group) {
        out.push(root._templateLeafEntry(entry, split, writable, blockReason))
        continue
      }
      if (entryGroup === "" || !entryGroup.startsWith(prefix)) continue
      const rest = entryGroup.substring(prefix.length)
      const slash = rest.indexOf("/")
      const part = slash >= 0 ? rest.substring(0, slash) : rest
      if (part !== "" && seen[part] !== true) {
        seen[part] = true
        subgroups.push(part)
      }
    }
    for (let i = 0; i < subgroups.length; i++) {
      const path = group === "" ? subgroups[i] : group + "/" + subgroups[i]
      const children = root._templateMenuBranch(list, path, split, writable, blockReason, depth + 1)
      if (children.length === 0) continue
      out.push({ label: subgroups[i], icon: "file-folder", cascade: children })
    }
    return out
  }

  function _templateMenuEntries(split, writable, blockReason) {
    const list = Array.isArray(root.templates) ? root.templates : []
    if (list.length === 0) return []
    return root._templateMenuBranch(list, "", split, writable, blockReason, 0)
  }

  // The Create cascade owns both the built-in blank entries and the discovered
  // templates. Remote folders and admin/root browsing never get template
  // entries: the backend copies templates on the local Files lane only.
  function _createMenuEntries(split) {
    const remote = root._isRemoteUri(split ? root.splitDir : root.dir)
    const elevated = split ? root.splitRootBrowseActive : root.rootBrowseActive
    const writable = split ? root.splitDirWritable : root.canCreateHere
    const blockReason = split ? root.splitCreateBlockReason : root.createBlockReason
    const entries = [
      { label: "New Folder", icon: "file-folder",
        payload: split ? "splitMkdir" : "mkdir",
        enabled: writable, disabledTip: writable ? "" : blockReason },
      { label: "New File", icon: "file",
        payload: split ? "splitNewfile" : "newfile",
        enabled: writable, disabledTip: writable ? "" : blockReason }
    ]
    if (!remote && !elevated) {
      const templateEntries = root._templateMenuEntries(split, writable, blockReason)
      if (templateEntries.length > 0) {
        entries.push({ separator: true })
        for (let i = 0; i < templateEntries.length; i++) entries.push(templateEntries[i])
      }
    }
    return { label: "Create", icon: "plus", cascade: entries }
  }

  function _newFromTemplate(entry, split) {
    if (!entry || typeof entry !== "object") return
    const source = String(entry.templateSource ?? "")
    if (source === "" || source.charAt(0) !== "/") return
    if (split) {
      if (root._isRemoteUri(root.splitDir) || root.splitRootBrowseActive) {
        root._showNotice("Templates are available for local folders only", true)
        return
      }
      if (!root.splitDirWritable) {
        root._showNotice(root.splitCreateBlockReason, true)
        return
      }
      root.activePane = "split"
    } else {
      if (root.trashOpen) {
        root._showNotice("Create files in a normal folder, not the Trash", true)
        return
      }
      if (root._isRemoteUri(root.dir) || root.rootBrowseActive) {
        root._showNotice("Templates are available for local folders only", true)
        return
      }
      if (!root.canCreateHere) {
        root._showNotice(root.createBlockReason, true)
        return
      }
    }
    const templateName = String(entry.templateName ?? entry.label ?? "Template")
    const comment = String(entry.templateComment ?? "").trim()
    root.prompt = {
      kind: split ? "splitTemplate" : "template",
      title: templateName,
      message: comment !== "" ? comment
        : "Enter a name for the new item from this template.",
      input: true,
      placeholder: "File name",
      accept: "Create",
      templateSource: source,
      templateName: templateName,
      templateComment: comment,
      templateSplit: split === true
    }
    root.promptValue = String(entry.templateSuggestedName ?? entry.label ?? "")
    root.promptOpen = true
    root._focusCreatePrompt()
  }

  // Every create prompt starts with its default name selected, so typing
  // replaces the whole suggestion instead of appending to it.
  function _focusCreatePrompt() {
    Qt.callLater(function() {
      promptField.grabFocus()
      promptField.input.selectAll()
    })
  }

  // ---------------------------------------------------------------- dialogs

  function _newFolder() {
    if (root.splitFocused) {
      root._splitNewFolder()
      return
    }
    if (!root.canCreateHere) {
      root._showNotice(root.trashOpen
        ? "Create folders in a normal folder, not the Trash"
        : root.createBlockReason, true)
      return
    }
    root.prompt = {
      kind: "mkdir",
      title: "New Folder",
      message: "Enter a name for the new folder.",
      input: true,
      placeholder: "Folder name",
      accept: "Create"
    }
    root.promptValue = "New Folder"
    root.promptOpen = true
    root._focusCreatePrompt()
  }

  function _newFile() {
    if (root.splitFocused) {
      root._splitNewFile()
      return
    }
    if (!root.canCreateHere) {
      root._showNotice(root.trashOpen
        ? "Create files in a normal folder, not the Trash"
        : root.createBlockReason, true)
      return
    }
    root.prompt = {
      kind: "newfile",
      title: "New File",
      message: "Enter a name for the new empty file.",
      input: true,
      placeholder: "File name",
      accept: "Create"
    }
    root.promptValue = "New File"
    root.promptOpen = true
    root._focusCreatePrompt()
  }

  // A finished copy or move selects exactly what it produced in the target
  // folder, replacing whatever was selected there before. The destination
  // reload is asynchronous, so the selection settles on a short timer.
  function _selectTransferTargets(paths, destination) {
    const list = Array.isArray(paths) ? paths.map(path => String(path)) : []
    if (list.length === 0 || String(destination ?? "") === "") return
    root._transferSelectPaths = list
    root._transferSelectDir = String(destination)
    root._transferSelectTries = 0
    root._transferSelectTimer.restart()
  }

  function _settleTransferSelection() {
    const dir = root._transferSelectDir
    const paths = root._transferSelectPaths
    if (dir === "" || !Array.isArray(paths) || paths.length === 0) {
      root._transferSelectTimer.stop()
      return
    }
    if (++root._transferSelectTries > 50) {
      root._transferSelectTimer.stop()
      root._transferSelectPaths = []
      root._transferSelectDir = ""
      return
    }
    const main = root.dir === dir
    const split = root.splitOpen && root.splitDir === dir
    if (!main && !split) return
    const rows = main ? root.rows : root.splitRows
    const wanted = Object.create(null)
    for (let i = 0; i < paths.length; i++) wanted[String(paths[i])] = true
    const picked = []
    const pickedKeys = []
    for (let i = 0; i < rows.length; i++) {
      if (wanted[String(rows[i].path)] === true) {
        picked.push(String(rows[i].path))
        pickedKeys.push(root._rowIdentity(rows[i]))
      }
    }
    if (picked.length === 0) return
    if (main) {
      root._setSelection(pickedKeys, picked, pickedKeys[0], picked[0])
      root.anchorPath = picked[0]
      root.anchorIndex = root._anchorIndexForPath(picked[0], false)
    } else {
      root._setSplitSelection(pickedKeys, picked, pickedKeys[0], picked[0])
      root.splitAnchorPath = picked[0]
      root.splitAnchorIndex = root._anchorIndexForPath(picked[0], true)
    }
    root._transferSelectTimer.stop()
    root._transferSelectPaths = []
    root._transferSelectDir = ""
    Qt.callLater(function() { root._centerRowInView(picked[0], !main) })
  }

  // A paste ends with its targets selected; center the first one with a plain
  // jump so the new entries are visible without an animated scroll.
  function _centerRowInView(path, split) {
    const index = root._pathRowIndex(path, split)
    if (index < 0) return
    const displayIndex = root._displayRowIndex(index, split)
    if (displayIndex < 0) return
    if (root._paneGroupedGrid(split)) {
      root._groupedReveal(displayIndex, split, true)
      return
    }
    const mode = split ? root.splitViewMode : root.mainViewMode
    const view = root._viewForMode(mode, split)
    if (!view) return
    view.positionViewAtIndex(displayIndex,
      mode === "details" ? ListView.Center : GridView.Center)
  }

  function _focusedScrollView() {
    return root._viewForMode(root.focusViewMode, root.splitFocused)
  }

  function _scrollToY(view, target) {
    if (view === null || view === undefined) return
    const minY = root._viewMinScroll(view)
    const maxY = root._viewMaxScroll(view)
    const to = Math.max(minY, Math.min(maxY, target))
    if (!MotionPolicy.enabled) {
      viewScrollAnimation.stop()
      view.contentY = to
      return
    }
    // One animation for every jump keeps repeated keys from stacking
    // animations: each press retargets the same scroll from its latest y.
    viewScrollAnimation.stop()
    viewScrollAnimation.target = view
    viewScrollAnimation.from = view.contentY
    viewScrollAnimation.to = to
    viewScrollAnimation.start()
  }

  function _scrollFocusedView(end) {
    const view = root._focusedScrollView()
    if (view === null || view === undefined) return
    root._scrollToY(view, end ? root._viewMaxScroll(view) : root._viewMinScroll(view))
  }

  function _scrollFocusedPage(direction) {
    const view = root._focusedScrollView()
    if (view === null || view === undefined) return
    const step = Math.max(40, (view.height || 0) * 0.9)
    root._scrollToY(view, view.contentY + direction * step)
  }

  function _revealIfNeeded(index) {
    const displayIndex = root._displayRowIndex(index, false)
    if (displayIndex < 0) return
    if (root._paneGroupedGrid(false)) {
      root._reveal(index)
      return
    }
    const view = root._viewForMode(root.mainViewMode, false)
    const item = view ? view.itemAtIndex(displayIndex) : null
    if (!item || item.y < view.contentY
        || item.y + item.height > view.contentY + view.height)
      root._reveal(index)
  }

  // Rename preselects the name but leaves the extension out of the selection,
  // so typing replaces "photo" in "photo.png" without retyping ".png". A
  // dotfile or a name without a dot keeps the whole name selected.
  function _renameBaseLength(name) {
    const text = String(name ?? "")
    const dot = text.lastIndexOf(".")
    return dot > 0 ? dot : text.length
  }

  // The backend refuses only a slash and NUL in a name, so live feedback uses
  // that same rule instead of inventing platform-specific ones it would then
  // contradict. The extension is not part of the highlighted base.
  function _renameIllegal(name) {
    return /[\/\x00]/.test(String(name ?? ""))
  }

  function _renameHighlightHtml() {
    const text = root.renameDraft
    const baseLength = root._renameBaseLength(text)
    const ink = String(Ui.solid("foreground_0")).replace(/"/g, "")
    const red = String(Ui.solid("red")).replace(/"/g, "")
    return '<font color="' + red + '">' + Listing.escapeHtml(text.substring(0, baseLength))
      + '</font><font color="' + ink + '">' + Listing.escapeHtml(text.substring(baseLength))
      + '</font>'
  }

  function _selectRenameBase(field) {
    if (!field?.visible || !field.enabled) return
    field.forceActiveFocus()
    field.select(0, root._renameBaseLength(field.text))
  }

  function _renameSelection() {
    if (root._selectedRows.length !== 1 || root.trashOpen) return
    const row = root._selectedRows[0]
    // The row menu disables Rename by the same parent capability; F2
    // reaches the same editor directly, so it refuses on the same fact
    // (with the backend's reason) instead of letting the write fail.
    if (!row) return
    const block = root._paneEntryWriteBlock(false)
    if (block !== "") {
      root._showNotice(block, true)
      return
    }
    let index = -1
    const identity = root._rowIdentity(row)
    for (let i = 0; i < root.rows.length; i++) {
      if (root._rowIdentity(root.rows[i]) === identity) { index = i; break }
    }
    // Enter edit mode before revealing/menus can force a large delegate
    // layout, and set the draft first so the field's first frame already
    // shows the name the selection is computed from. Scrolling an offscreen
    // row is deferred until after the edit state is visible.
    root.renameDraft = String(row.name ?? "")
    root.renamingPath = String(row.path ?? "")
    root.renamingKey = identity
    root.renameBusy = false
    root._closeMenus()
    if (index >= 0) Qt.callLater(function() { root._revealIfNeeded(index) })
  }

  function _cancelRename() {
    root.renamingPath = ""
    root.renamingKey = ""
    root.renameDraft = ""
    root.renameBusy = false
    root._focusView()
  }

  function _commitRename() {
    if (root.renamingPath === "" || root.renameBusy) return
    const target = root.renamingPath
    const name = root.renameDraft.trim()
    if (name === "") {
      root._showNotice("A name is required", true)
      return
    }
    if (name === FilePickerModel.basename(target)) {
      root._cancelRename()
      return
    }
    root.renameBusy = true
    const previousKey = root.renamingKey
    root._mutate("rename", { path: target, name: name,
      pathKey: previousKey }, result => {
      const entry = result.entry && typeof result.entry === "object" ? result.entry : null
      const path = String(entry?.path ?? "")
      root.renamingPath = ""
      root.renamingKey = ""
      root.renameDraft = ""
      root.renameBusy = false
      root._focusView()
      // The backend already returned the renamed entry. Splice it into the
      // visible listing before asking for a fresh read, so the new name is on
      // screen immediately instead of waiting for a full directory refresh.
      if (entry !== null && path !== "") {
        const next = root.baseEntries.slice()
        const at = next.findIndex(row => String(row?.path ?? "") === target)
        if (at >= 0) next[at] = entry
        root.baseEntries = next
        root._updateSearchRename(previousKey, entry)
        root._rebuild()
        // Search and Filter can legitimately hide the new name (the query no
        // longer matches it). Select it only when the rebuilt list shows it,
        // so a hidden result does not raise a false "path not found".
        if (root._pathRowIndex(path, false) >= 0) {
          root._pendingSelect = path
          root._selectPending()
        } else {
          root._pruneSelection()
        }
      }
      root._recordRenameHistory(target, path)
      root._reload()
    }, error => {
      root.renameBusy = false
      root._showNotice(error.message ?? "Could not rename the entry", true)
    })
  }

  function _restoreSelection() {
    if (!root.trashOpen || root.selectedPaths.length === 0) return
    root._restorePaths(root._selectionIdentities(false))
  }

  function _restoreAllTrash() {
    if (!root.trashOpen) return
    const paths = []
    for (let i = 0; i < root.baseEntries.length; i++) {
      const path = String(root.baseEntries[i]?.path ?? "")
      if (path !== "") paths.push(path)
    }
    if (paths.length === 0) return
    root._restorePaths(paths)
  }

  function _restorePaths(paths) {
    if (paths.length === 0) return
    const count = paths.length + (paths.length === 1 ? " item" : " items")
    root._runFileOperation("restoreTrash", { paths: paths }, {
      kind: "restore", label: "Restoring " + count, cancelledLabel: "Restore cancelled",
      error: "The restore failed", success: () => "Restored " + count,
      failure: (result, failed) => ({
        label: failed.length + (failed.length === 1
          ? " item could not be restored" : " items could not be restored")
      })
    }, (result, ok) => {
      if (ok) root._clearSelection()
      root._reload()
    })
  }

  function _confirmEmptyTrash() {
    // Every entry point is already disabled by trashHasItems; the prompt
    // itself stays guarded so a stale keyboard action cannot open it.
    if (!root.trashHasItems) return
    root.prompt = {
      kind: "emptyTrash",
      title: "Empty Trash",
      message: "Permanently delete every item in the Trash? This cannot be undone.",
      input: false,
      danger: true,
      accept: "Empty Trash"
    }
    root.promptValue = ""
    root.promptOpen = true
  }

  function _emptyTrash() {
    const title = result => "Emptied the Trash (" + (Number(result.removed) || 0) + " removed)"
    root._runFileOperation("emptyTrash", {}, {
      kind: "emptyTrash", label: "Emptying the Trash", cancelledLabel: "Empty Trash cancelled",
      error: "Could not empty the Trash", success: title,
      failure: (result, failed) => {
        const files = Number(result.failedFiles) || 0
        const folders = Number(result.failedFolders) || 0
        const parts = []
        if (files > 0) parts.push(files + (files === 1 ? " file" : " files"))
        if (folders > 0) parts.push(folders + (folders === 1 ? " folder" : " folders"))
        if (parts.length === 0)
          parts.push(failed.length + (failed.length === 1 ? " item" : " items"))
        const reason = String(failed[0]?.message ?? "")
        return { label: title(result), keepSummary: true,
          summaryText: parts.join(" • ") + " could not be deleted" + (reason ? " • " + reason : "") }
      }
    }, result => {
      if (!result.cancelled) root._clearSelection()
      root._reload()
    })
  }

  function _openTerminal(path) {
    const folder = String(path ?? root.dir)
    if (root._isRemoteUri(folder)) {
      root._showNotice("A terminal opens local folders only", true)
      return
    }
    if (root.rootBrowseActive && (folder === root._rootBrowsePath
        || folder.startsWith(root._rootBrowsePath + "/"))) {
      root._showNotice("A terminal cannot enter the root-only view", true)
      return
    }
    root._request("openTerminal", { path: folder }, function() {}, error => {
      root._showNotice(error.message ?? "Could not open a terminal", true)
    })
  }

  function _copyPath() {
    if (root.splitFocused) {
      root._splitCopyPath()
      return
    }
    if (root._selectedRows.length === 0) {
      root._showNotice("Select an entry first")
      return
    }
    const paths = []
    for (let i = 0; i < root._selectedRows.length; i++) {
      const row = root._selectedRows[i]
      paths.push(root._displayPath(String(row.originalPath ?? row.path)))
    }
    Quickshell.clipboardText = paths.join("\n")
    root._showNotice(paths.length === 1 ? "Copied path" : "Copied " + paths.length + " paths")
  }

  readonly property string _searchHighlight: {
    const color = Qt.color(Ui.solid("yellow"))
    return "rgba(" + Math.round(color.r * 255) + ", " + Math.round(color.g * 255)
      + ", " + Math.round(color.b * 255) + ", 0.45)"
  }

  // Search hits are drawn as rich text: the name slot keeps its own layout and
  // a span background is the only inline highlight a Text can paint. Every
  // run is escaped, so a filename containing markup stays a filename.
  // The result's subtext is its containing folder. It runs through the same
  // matcher so a path-only hit shows exactly where the query landed.
  function _searchPathHtml(path, query) {
    return Listing.searchPathHtml(path, query, root._searchHighlight)
  }

  function _searchMatchHtml(name, query) {
    return Listing.searchMatchHtml(name, query, root._searchHighlight)
  }

  function _confirmDelete() {
    if (root.splitFocused) {
      root._confirmSplitDelete()
      return
    }
    const count = root._selectedRows.length
    if (count === 0) return
    const accent = String(Ui.solid("accent"))
    const target = count === 1
      ? Listing.escapeHtml(root._selectedRows[0].name)
      : count + " selected items"
    root.prompt = {
      kind: "delete",
      title: "Delete permanently",
      message: "Delete <u><font color=\"" + accent + "\">" + target
        + "</font></u> permanently? This cannot be undone.",
      messageFormat: "rich",
      input: false,
      danger: true,
      accept: "Delete"
    }
    root.promptValue = ""
    root.promptOpen = true
  }

  function _showProperties() {
    if (root.splitFocused) {
      root._splitProperties()
      return
    }
    ++root._propertiesGen
    const selected = root._selectedRows
    if (selected.length === 0) return
    if (selected.length > 1) {
      let folders = 0
      let files = 0
      let bytes = 0
      const parents = {}
      let mixedLocation = false
      for (let i = 0; i < selected.length; i++) {
        const row = selected[i]
        if (row.isDir === true) folders++
        else {
          files++
          bytes += Number(row.size) || 0
        }
        const parent = FilePickerModel.parentPath(String(row.path ?? ""))
        if (i === 0) parents.first = parent
        else if (parent !== parents.first) mixedLocation = true
      }
      root.prompt = {
        kind: "properties",
        title: "Properties",
        message: selected.length + " items selected",
        input: false,
        lines: [
          { label: "Selection", value: selected.length + " items" },
          { label: "Folders", value: String(folders) },
          { label: "Files", value: String(files) },
          { label: "Size", value: FilePickerModel.formatSize(bytes) + " (files)" },
          { label: "Location", value: mixedLocation
            ? "Multiple locations" : root._displayPath(parents.first) }
        ],
        accept: "Close"
      }
      root.promptOpen = true
      return
    }
    root._showPropertiesFor(selected[0].path, root._rootBrowsePath, "main")
  }

  // Alt+Enter describes what the focused pane points at: the selection when
  // there is one, otherwise the folder shown in that pane. Trash has no
  // folder on disk to describe, so the shortcut stays inert there.
  function _propertiesForFocused() {
    const split = root.splitFocused
    const selected = split ? root.splitSelectedRows : root._selectedRows
    if (selected.length > 0) {
      root._showProperties()
      return
    }
    const dir = split ? root.splitDir : root.dir
    if (String(dir) === "" || String(dir) === "trash:") return
    root._showPropertiesFor(dir,
      split ? root._splitRootBrowsePath : root._rootBrowsePath,
      split ? "split" : "main")
  }

  function _promptAccept() {
    if (root.closePrompt !== null) {
      root._dismissClosePrompt()
      root.controller.app.stopAndClose(root._windowKey)
      return
    }
    if (!root.promptOpen) return
    const kind = String(root.prompt.kind ?? "")
    const value = root.promptValue.trim()
    if (kind === "properties" || kind === "deviceProperties"
        || kind === "networkProperties" || kind === "executable") {
      root._closePrompt()
      return
    }
    if (kind === "gitDiscard" || kind === "gitRestore") {
      const rows = root.prompt.gitRows ?? []
      const pane = String(root.prompt.gitPane ?? "main")
      const all = root.prompt.gitAll === true
      const command = kind === "gitRestore" ? "gitRestore" : "gitDiscard"
      root._closePrompt()
      if (all) root._sendGitAllAction(command, pane)
      else root._sendGitAction(command, rows, pane)
      return
    }
    if (kind === "delete") {
      root._closePrompt()
      root._deleteSelection()
      return
    }
    if (kind === "splitDelete") {
      root._closePrompt()
      root._deleteSplitSelection()
      return
    }
    if (kind === "emptyTrash") {
      root._closePrompt()
      root._emptyTrash()
      return
    }
    if (kind === "moveMountPoint") {
      const request = root.prompt.mountArgs
      root._closePrompt()
      root._runMountPoint(request, false)
      return
    }
    if (kind === "fileConflict") {
      root._resolveFileConflict(false)
      return
    }
    if (kind === "unlock") {
      const device = root._unlockDevice
      const secret = root.promptValue
      root._closePrompt()
      root._unlockVolume(device, secret)
      return
    }
    if (kind === "template" || kind === "splitTemplate") {
      if (value === "") return
      const split = kind === "splitTemplate"
      const directory = split ? root.splitDir : root.dir
      const templateSource = String(root.prompt.templateSource ?? "")
      if (directory === "" || templateSource === "") return
      const target = FilePickerModel.joinPath(directory, value)
      root._mutate("newFromTemplate", {
        path: target, template: templateSource
      }, result => {
        root._closePrompt()
        const created = String(result.entry?.path ?? target)
        if (split) root._loadSplitDir(directory, false, created)
        else {
          root._pendingSelect = created
          root._reload()
        }
      }, error => root._showNotice(
        String(error.message ?? "Could not create the file from the template"), true))
      return
    }
    if (value === "") return
    if (kind === "mkdir" || kind === "newfile") {
      const target = FilePickerModel.joinPath(root.dir, value)
      root._mutate(kind === "mkdir" ? "mkdir" : "newFile", {
        path: target
      }, result => {
        root._closePrompt()
        // The list reply is the proof that the entry exists. Queue the
        // selection before reloading; selecting against the pre-create rows is
        // what used to report a false "path not found" after a good mkdir.
        root._pendingSelect = String(result.entry?.path ?? target)
        root._reload()
      }, error => root._showNotice(error.message ?? "Could not create the entry", true))
      return
    }
    if (kind === "splitMkdir" || kind === "splitNewfile") {
      const destination = root.splitDir
      if (destination === "") return
      const target = FilePickerModel.joinPath(destination, value)
      root._mutate(kind === "splitMkdir" ? "mkdir" : "newFile", {
        path: target
      }, result => {
        root._closePrompt()
        root._loadSplitDir(destination, false,
          String(result.entry?.path ?? target))
      }, error => root._showNotice(error.message ?? "Could not create the entry", true))
    }
  }

  function _requestClose() {
    if (root.controller) return root.controller.app.requestCloseWindow(root._windowKey, "chrome-close")
    if (FileManagerBackend.busyFor(root._windowKey)) root._showClosePrompt()
    else if (root.window) root.window.visible = false
  }

  function _showClosePrompt() {
    if (FileManagerBackend.closingFor(root._windowKey)) return
    const opening = root.closePrompt === null
    if (opening) root._closePromptFocus = root.window?.activeFocusItem ?? null
    const canCancel = FileManagerBackend.canCancelFor(root._windowKey)
    root.closePrompt = {
      kind: "closeBusy",
      title: "Operation in progress",
      message: FileManagerBackend.closeLabelFor(root._windowKey) + " in progress."
        + (canCancel
          ? " Stop cancellable work and close when all operations have finished, or keep working."
          : " Wait for the operation to finish before closing this window."),
      input: false,
      danger: true,
      accept: canCancel ? "Stop and close" : "Keep working"
    }
    if (opening) Qt.callLater(function() {
      if (root.closePrompt !== null) promptCard.forceActiveFocus()
    })
  }

  function _syncClosePrompt() {
    if (root.closePrompt === null) return
    if (FileManagerBackend.busyFor(root._windowKey)) root._showClosePrompt()
    else root._dismissClosePrompt()
  }

  function _dismissClosePrompt() {
    const focus = root._closePromptFocus
    root._closePromptFocus = null
    root.closePrompt = null
    if (focus?.visible) focus.forceActiveFocus()
  }

  function _dismissPrompt() {
    if (root.closePrompt !== null) root._dismissClosePrompt()
    else root._closePrompt()
  }

  function _closePrompt() {
    ++root._propertiesGen
    root._stopDeviceHealth()
    root.promptOpen = false
    root.promptValue = ""
    root._unlockDevice = null
    const conflict = root._fileConflict
    root._fileConflict = null
    if (conflict?.discard) conflict.discard()
  }

  // ------------------------------------------------------------------ menus

  // Why removing the pane's selection from its parent is refused, in the
  // backend's words, or "" when it is allowed or the listing facts cannot
  // judge (search rows live under other parents; the entry-capability
  // probe arbitrates those). Rename, trash, delete, cut and duplicate all
  // act on the containing directory, so they read this one capability
  // instead of the entry's own write bit: a read-only file in a writable
  // folder renames and trashes fine, and a writable file in a read-only
  // folder does neither. Menu construction and the keyboard entry points
  // share this hel, so every path answers the same way.
  function _paneEntryWriteBlock(split) {
    if (root.trashOpen) return ""
    const paneDir = split ? root.splitDir : root.dir
    const writable = split ? root.splitDirWritable : root.dirWritable
    if (paneDir === "" || writable) return ""
    const rows = split ? root.splitSelectedRows : root._selectedRows
    if (rows.length === 0) return ""
    const children = rows.every(entry =>
      root._parentLocation(String(entry?.path ?? "")) === paneDir)
    if (!children) return ""
    return split ? root.splitCreateBlockReason : root.createBlockReason
  }

  // A device node cannot be mutated from the file manager at all, and a
  // folder the current permission context cannot enter is unusable for
  // every action that has to read it. Disable the operations that would
  // fail instead of letting the menu offer them and leaving the backend
  // to reject the request. For a device the Open action is disabled too:
  // opening /dev/null from here would launch it, which is never a useful
  // file-manager action. Destination operations (Paste, copy/move to the
  // other pane) are judged by their destination at construction time,
  // never by the selected entry, so they are not disabled here.
  function _disableRowMenuOps(entries, selected, row) {
    const hasDevice = selected.some(entry => entry.kind === "device"
      || (entry.isDir !== true
        && String(entry.path ?? "").startsWith("/dev/")))
    // A folder the current permission context cannot enter is unusable for
    // every action that has to read it, not just for writes. The restriction
    // check is the same one that paints the row red and guards activation, so
    // Root Mode (which makes the check answer false) keeps every action open.
    const restricted = selected.some(entry =>
      root._restrictedFolder(entry, root.splitFocused))
    const parentBlock = root._paneEntryWriteBlock(root.splitFocused)
    const noneReadable = selected.length > 0
      && selected.every(entry => entry.readable === false)
    const removeOps = [
      "rename", "bulkRename", "cut", "duplicate", "trash", "delete", "shred",
      "splitBulkRename", "splitCut", "splitDuplicate", "splitTrash", "splitDelete",
      "splitShred"
    ]
    const copyOps = ["copy", "splitCopy"]
    const destOps = [
      "paste", "splitPaste", "copyToRight", "moveToRight",
      "splitCopyOther", "splitMoveOther"
    ]
    const navigateOps = [
      "open", "openNewTab", "openSplit", "terminal", "splitOpen",
      "splitOpenNewTab", "splitOpenTerminal"
    ]
    const tips = {}
    let disabled = []
    if (hasDevice) {
      disabled = removeOps.concat(copyOps, destOps, navigateOps, [
        "rootBrowse", "splitRootBrowse", "addBookmark", "removeBookmarkPath"
      ])
    } else {
      if (restricted)
        disabled = disabled.concat(removeOps, copyOps, navigateOps)
      if (parentBlock !== "") {
        disabled = disabled.concat(removeOps)
        for (const payload of removeOps) tips[payload] = parentBlock
      }
      if (noneReadable) {
        disabled = disabled.concat(copyOps)
        for (const payload of copyOps)
          tips[payload] = "The selected item cannot be read"
      }
      // Split-pane transfers into the main pane are destination writes
      // the split menu builder cannot judge at construction time.
      if (root.splitFocused && !root.dirWritable && !root.trashOpen) {
        disabled = disabled.concat(["splitCopyOther", "splitMoveOther"])
        tips["splitCopyOther"] = root.createBlockReason
        tips["splitMoveOther"] = root.createBlockReason
      }
    }
    if (disabled.length === 0) return entries
    // A consolidated group carries its actions one level down, so the same
    // availability rule has to reach the children. An entry that already
    // declared itself unavailable keeps that answer and its reason.
    const disable = list => {
      for (let i = 0; i < list.length; i++) {
        const entry = list[i]
        if (entry.separator === true) continue
        const payload = String(entry.payload ?? "")
        if (disabled.includes(payload) && entry.enabled !== false) {
          entry.enabled = false
          if (tips[payload] !== undefined && !entry.disabledTip)
            entry.disabledTip = tips[payload]
        }
        const cascade = entry.cascade
        if (cascade !== null && cascade !== undefined
            && typeof cascade.length === "number") disable(cascade)
      }
    }
    disable(entries)
    return entries
  }

  // Entry-level capabilities the listing facts cannot judge (a search
  // row's parent is not the pane directory) are asked of the backend
  // when the row menu opens and patched into the visible menu, the same
  // no-wait pattern the original-location check uses. Only a refusal
  // patches: an allowed answer leaves the synchronous construction as
  // built, and a failed probe leaves the backend to arbitrate.
  property int _entryCapsGen: 0

  function _checkEntryCapabilities() {
    const target = root._menuTarget
    if (target === null || target === undefined) return
    if (target.kind !== "rows" && target.kind !== "splitRows") return
    if (target.network !== undefined || target.device !== undefined) return
    if (root.trashOpen) return
    const split = target.kind === "splitRows"
    const rows = split ? root.splitSelectedRows : root._selectedRows
    if (!rows || rows.length !== 1) return
    const generation = ++root._entryCapsGen
    root._request("capabilities", { path: root._rowIdentity(rows[0]),
      replaceKey: "entryCaps" }, result => {
      if (generation !== root._entryCapsGen || !root.menuOpen
          || root._menuTarget !== target) return
      root._patchEntryCaps(split, result)
    }, () => {})
  }

  function _patchEntryCaps(split, caps) {
    if (!caps || typeof caps !== "object") return
    const renamePayload = split ? "splitRename" : "rename"
    const map = split ? {
        "splitCut": "rename", "splitTrash": "remove",
        "splitDelete": "remove", "splitShred": "remove",
        "splitDuplicate": "rename"
      } : {
        "rename": "rename", "cut": "rename", "trash": "remove",
        "delete": "remove", "shred": "remove", "duplicate": "rename"
      }
    map[renamePayload] = "rename"
    root._menuEntries = root._menuEntries.map(entry => {
      const key = map[String(entry?.payload ?? "")]
      // Only a confirmed denial disables. An indeterminate answer
      // (unknown: the protocol cannot report this operation) leaves
      // the action enabled and the backend arbitrates at execution,
      // exactly as a supported answer does.
      if (key === undefined || caps[key] !== false
          || caps[key + "State"] === "unknown") return entry
      const reason = String(caps[key + "Reason"] ?? "")
      return Object.assign({}, entry, { enabled: false,
        disabledTip: reason !== "" ? reason : String(entry.disabledTip ?? "") })
    })
  }

  // ------------------------------------------------------------ open with
  //
  // The backend resolves the selected paths to MIME types, the system's
  // associations and the recently used applications recorded for the primary
  // type. Resolution is requested when the menu opens and patched into the
  // already visible "Open with" cascade, so neither the menu nor the picker
  // waits for application discovery. Results are cached per selection, so
  // reopening the same menu paints its cascade on the first frame.
  //
  // One entry is { apps, recentApps, mimeTypes, defaultId, sharedDefaultId }.
  property var _openWithCache: ({})
  // MIME types survive a history invalidation: a launch that follows one must
  // still know which history bucket to record into without asking the backend
  // for the association answer again.
  property var _openWithTypes: ({})
  property string _openWithSignature: ""
  property int _openWithGeneration: 0

  // --------------------------------------------------------------- printing
  //
  // Discovery is one process-wide snapshot, refreshed asynchronously on the
  // backend's Print lane. The context menu only reads the snapshot that exists
  // when it opens; a reply that arrives later never edits an open menu, so the
  // Print group cannot pop in under the pointer. The app starts one prefetch
  // as it opens; the dialog and a submitted job may refresh the session cache,
  // but a menu open or close never starts a CUPS read. Entries carry their MIME
  // type, so printability is resolved from the same document facts the listing
  // already has.
  property var _printStatus: FileManagerBackend.printStatus
  property bool _printSubmitBusy: false
  // The print surface is loaded on the first Print as... action.
  readonly property var printDialog: printDialogLoader.item

  function _printMimeSupported(mime, formats) {
    const target = String(mime ?? "").toLowerCase()
    if (target === "" || !Array.isArray(formats)) return false
    for (const format of formats) {
      const value = String(format ?? "").toLowerCase()
      if (value === "application/octet-stream" || value === "application/vnd.cups-raw"
          || value === target) return true
      if (value.endsWith("/*") && target.startsWith(value.slice(0, -1))) return true
    }
    return false
  }

  function _printSelection(rows, pane) {
    if (!Array.isArray(rows) || rows.length === 0) return null
    if (root.trashOpen) return null
    const split = pane === "split"
    if (split ? root.splitRootBrowseActive : root.rootBrowseActive) return null
    if (root._isRemoteUri(split ? root.splitDir : root.dir)) return null
    const status = root._printStatus
    if (status === null || status.available !== true) return null
    const printers = Array.isArray(status.printers) ? status.printers : []
    if (printers.length === 0) return null
    const paths = []
    const targets = []
    const mimes = []
    for (const entry of rows) {
      if (!entry || entry.broken === true || entry.kind === "device") return null
      if (entry.isDir === true) return null
      const path = String(entry.path ?? "")
      const mime = String(entry.mime ?? "")
      if (path === "" || path.charAt(0) !== "/" || path.startsWith("/dev/")) return null
      if (mime === "" || mime === "application/octet-stream") return null
      const target = root._identityArg(entry)
      if (target === "") return null
      paths.push(path)
      targets.push(target)
      mimes.push(mime)
    }
    if (paths.length === 0) return null
    const defaultPrinter = String(status.defaultPrinter ?? "")
    const defaultRecord = printers.find(record => String(record.name ?? "") === defaultPrinter)
    const printableDefault = defaultRecord !== undefined && defaultRecord.accepting !== false
      && mimes.every(mime => root._printMimeSupported(mime, defaultRecord.formats))
    // Print as... needs one queue that can accept the whole selection. A
    // different queue may support it even when the default cannot.
    const printAs = printers.some(record => record.accepting !== false
      && mimes.every(mime => root._printMimeSupported(mime, record.formats)))
    if (!printableDefault && !printAs) return null
    return { paths: paths, targets: targets, mimes: mimes,
      defaultPrinter: defaultPrinter, printableDefault: printableDefault,
      printAs: printAs }
  }

  function _printMenuEntries(rows, pane) {
    const selection = root._printSelection(rows, pane)
    if (selection === null) return null
    const entries = []
    if (selection.printableDefault)
      entries.push({ label: "Print", icon: "printer", payload: "print" })
    if (selection.printAs)
      entries.push({ label: "Print as…", icon: "printer", payload: "printAs" })
    return entries
  }

  function _refreshPrintStatus() {
    // A failed refresh keeps the backend's last usable snapshot, so a known
    // Print action never disappears from the next menu because of one failure.
    FileManagerBackend.refreshPrintStatus()
  }

  function _printTitle(rows) {
    if (rows.length === 1) return String(rows[0]?.name ?? "")
    return rows.length + " items"
  }

  // The regular Print action is deliberately stateless: no options are sent,
  // so the queue's current defaults apply and no Print as... preference can
  // leak into it.
  function _printRows(rows, pane) {
    const selection = root._printSelection(rows, pane)
    if (selection === null || !selection.printableDefault) return
    if (root._printSubmitBusy) {
      root._showNotice("A print job is already being sent")
      return
    }
    root._printSubmitBusy = true
    const printer = selection.defaultPrinter
    root._request("printSubmit", {
      printer: printer, paths: selection.targets, options: {}
    }, result => {
      root._printSubmitBusy = false
      // Acceptance by CUPS is not a printed page. The wording keeps the two
      // states distinct.
      const documents = Number(result.documents ?? selection.paths.length)
      root._showNotice("Sent " + documents
        + (documents === 1 ? " document to " : " documents to ") + printer)
      root._refreshPrintStatus()
    }, error => {
      root._printSubmitBusy = false
      root._showNotice(String(error.message ?? "Could not send the print job"), true)
    })
  }

  // Both printing shortcuts use the row menu's own capture and eligibility
  // pass. Ctrl+P submits with the default queue and its current settings;
  // Ctrl+Shift+P opens the same dialog the menu's Print as… does. Neither
  // path adds a backend command or invents its own compatibility rule.
  function _printFocusedSelection(printAs) {
    const rows = root.focusSelectedRows
    const pane = root.splitFocused ? "split" : "main"
    if (rows.length === 0) return false
    const selection = root._printSelection(rows, pane)
    if (selection === null) return false
    if (printAs === true) {
      if (!selection.printAs) return false
      root._openPrintDialog(rows, pane)
      return true
    }
    if (!selection.printableDefault) return false
    root._printRows(rows, pane)
    return true
  }

  function _openPrintDialog(rows, pane) {
    const selection = root._printSelection(rows, pane)
    if (selection === null || !selection.printAs) return
    root._beginDialog("print")
    if (!printDialogLoader.active) printDialogLoader.active = true
    const dialog = printDialogLoader.item
    if (dialog === null) {
      root._endDialog("print")
      return
    }
    dialog.open({
      paths: selection.targets,
      label: root._printTitle(rows),
      preferred: String(root.controller.app.prefs.printPrinter ?? "")
    })
  }

  function _rememberPrintOptions(printer, values) {
    const name = String(printer ?? "")
    if (name === "" || values === null || values === undefined) return
    const all = Object.assign({}, root.controller.app.prefs.printOptions ?? {})
    all[name] = values
    root.controller.app.setPref("printOptions", all)
    root.controller.app.setPref("printPrinter", name)
  }

  // The paths one "Open with" action may launch. Remote URIs, root-mode
  // paths and device nodes are refused here: an application launched with
  // them would receive a location it cannot open. Trash entries are restored
  // through their own menu.
  function _openWithTargets(selected, pane) {
    if (root.trashOpen) return []
    if (pane === "split" ? root.splitRootBrowseActive : root.rootBrowseActive) return []
    if (root._isRemoteUri(pane === "split" ? root.splitDir : root.dir)) return []
    const targets = []
    for (let i = 0; i < selected.length; i++) {
      const entry = selected[i]
      if (!entry || entry.broken === true || entry.kind === "device") return []
      const path = String(entry.path ?? "")
      if (path === "" || path.charAt(0) !== "/") return []
      if (entry.isDir !== true && path.startsWith("/dev/")) return []
      targets.push(root._identityArg(entry))
    }
    return targets
  }

  function _openWithRecord(signature) {
    return signature === "" ? undefined : root._openWithCache[signature]
  }

  function _openWithIcon(app) {
    const icon = String(app?.icon ?? "")
    return icon !== "" ? AppIcons.url(icon, "package-open") : Icons.url("package-open")
  }

  // An entry without a desktop id cannot be launched and is not an
  // application; a missing name or icon is unresolved metadata, not an empty
  // result. Both lists use that one rule.
  function _openWithApps(record, key) {
    if (record === undefined || !Array.isArray(record[key])) return []
    return record[key].filter(app => String(app?.id ?? "") !== "")
  }

  function _openWithHasApps(record) {
    return root._openWithApps(record, "apps").length > 0
      || root._openWithApps(record, "recentApps").length > 0
  }

  // `record` is undefined while the association reply is still in flight.
  function _openWithCascade(record) {
    const entries = []
    if (record === undefined) {
      entries.push({ label: "Finding applications…", enabled: false,
        payload: "openWithPending" })
    } else {
      const recents = root._openWithApps(record, "recentApps")
      const recentIds = Object.create(null)
      for (const app of recents) {
        const id = String(app?.id ?? "")
        recentIds[id] = true
        entries.push({ label: String(app.name ?? id), iconSource: root._openWithIcon(app),
          payload: "openWithApp", appId: id })
      }
      // An application that is both recent and compatible belongs to the
      // recent group only; the remaining list is what is left after that.
      const remaining = []
      for (const app of root._openWithApps(record, "apps")) {
        const id = String(app?.id ?? "")
        if (recentIds[id] === true) continue
        remaining.push(app)
      }
      // The recent group's separator exists only when a second group follows.
      if (recents.length > 0 && remaining.length > 0) entries.push({ separator: true })
      for (const app of remaining) {
        const id = String(app?.id ?? "")
        entries.push({ label: String(app.name ?? id), iconSource: root._openWithIcon(app),
          payload: "openWithApp", appId: id })
      }
      if (entries.length > 0) entries.push({ separator: true })
    }
    entries.push({ label: "Choose app", icon: "package-open", payload: "openWithPicker" })
    return entries
  }

  function _openWithEntry(selected, pane) {
    const targets = root._openWithTargets(selected, pane)
    if (targets.length === 0) return null
    const record = root._openWithRecord(root._identitySignature(targets))
    // A cascade with no application to offer is a dead end. The picker is the
    // action then and opens directly from the root row. A record still in
    // flight is not empty: it keeps the cascade so its pending row resolves in
    // place.
    if (record !== undefined && record.unknown !== true
        && !root._openWithHasApps(record)) {
      return { label: "Open in", icon: "package-open", payload: "openWithPicker",
        openWithDirect: true }
    }
    return {
      label: "Open with",
      icon: "package-open",
      payload: "openWith",
      cascade: root._openWithCascade(record)
    }
  }

  // The default application's icon for the "Open" row. Only a file-only
  // selection can name one, and only when every selected type resolves to the
  // same default application; otherwise the caller keeps its generic icon. An
  // empty answer is the fallback, not a broken image.
  function _openWithOpenIcon(selected, record) {
    if (!record || selected.length === 0) return ""
    for (const entry of selected) if (entry?.isDir === true) return ""
    const shared = String(record.sharedDefaultId ?? "")
    if (shared === "") return ""
    const lists = [record.apps, record.recentApps]
    for (const list of lists) {
      if (!Array.isArray(list)) continue
      for (const app of list) {
        if (String(app?.id ?? "") !== shared) continue
        const icon = String(app?.icon ?? "")
        return icon !== "" ? AppIcons.url(icon, "") : ""
      }
    }
    return ""
  }

  function _openWithRowIcon(selected, pane) {
    const targets = root._openWithTargets(selected, pane)
    if (targets.length === 0) return ""
    return root._openWithOpenIcon(selected,
      root._openWithRecord(root._identitySignature(targets)))
  }

  function _recordOpenWith(signature, result) {
    const types = Array.isArray(result.mimeTypes) ? result.mimeTypes : []
    if (types.length > 0) {
      const next = Object.assign({}, root._openWithTypes)
      const keys = Object.keys(next)
      if (next[signature] === undefined && keys.length >= 24) delete next[keys[0]]
      next[signature] = types
      root._openWithTypes = next
    }
    const record = {
      apps: Array.isArray(result.apps) ? result.apps : [],
      recentApps: Array.isArray(result.recentApps) ? result.recentApps : [],
      mimeTypes: types,
      unknown: result.unknown === true,
      mixed: result.mixed === true,
      defaultId: String(result.defaultId ?? ""),
      sharedDefaultId: String(result.sharedDefaultId ?? "")
    }
    root._storeOpenWith(signature, record)
    return record
  }

  function _resolveOpenWith(selected, pane, after) {
    const targets = root._openWithTargets(selected, pane)
    if (targets.length === 0) return
    const signature = root._identitySignature(targets)
    root._openWithSignature = signature
    const cached = root._openWithRecord(signature)
    if (cached !== undefined) {
      if (after) after(cached)
      return
    }
    const generation = ++root._openWithGeneration
    // History travels with the request: the backend already knows the MIME
    // types, so the shell never keeps a second application inventory just to
    // resolve desktop ids.
    root._request("openWithCandidates",
      { paths: targets, recent: root.controller.app.prefs.recentOpenWith ?? {} }, result => {
      if (generation !== root._openWithGeneration) return
      const record = root._recordOpenWith(signature, result)
      root._patchOpenWith(signature, record)
      if (after) after(record)
    }, error => {
      if (generation !== root._openWithGeneration) return
      // A failed lookup is not an empty association answer. Leave the cache
      // untouched so the next menu open retries instead of pinning every
      // later selection to the picker fallback.
      root._showNotice(String(error.message ?? "Could not read application associations"), true)
    })
  }

  function _storeOpenWith(signature, record) {
    const next = Object.assign({}, root._openWithCache)
    const keys = Object.keys(next)
    if (next[signature] === undefined && keys.length >= 24) delete next[keys[0]]
    next[signature] = record
    root._openWithCache = next
  }

  function _invalidateOpenWith(signature) {
    if (root._openWithCache[signature] === undefined) return
    const next = Object.assign({}, root._openWithCache)
    delete next[signature]
    root._openWithCache = next
  }

  // Patch the open menu in place. A closed menu, or a menu that now describes
  // a different selection, is never rewritten by a stale reply. The Open row
  // gets its default-application icon in the same pass, so the menu never
  // shows a stale glyph after the answer lands.
  function _patchOpenWith(signature, record) {
    if (!root.menuOpen || root._openWithSignature !== signature) return
    const target = root._menuTarget
    const rows = target && (target.kind === "rows" || target.kind === "splitRows")
      ? target.rows : []
    const pane = target?.pane === "split" ? "split" : "main"
    const openPayload = pane === "split" ? "splitOpen" : "open"
    const iconSource = root._openWithOpenIcon(rows, record)
    root._menuEntries = root._menuEntries.map(entry => {
      // The first answer can turn the pending cascade into the direct picker
      // action, so the row is re-derived rather than only its children.
      if (entry.payload === "openWith" || entry.openWithDirect === true) {
        const replacement = root._openWithEntry(rows, pane)
        return replacement !== null ? replacement : entry
      }
      if (entry.payload === openPayload && String(entry.iconSource ?? "") !== iconSource)
        return Object.assign({}, entry, { iconSource: iconSource })
      return entry
    })
  }

  // History is per MIME type and capped at three: a reused application moves
  // to the front, a new one pushes the oldest out. It is written only after a
  // launch succeeds, and the association cache for that selection is dropped
  // so the next menu paints the new order instead of the old one.
  function _rememberOpenWith(targets, appId) {
    if (appId === "") return
    const signature = root._identitySignature(targets)
    const record = root._openWithRecord(signature)
    const types = record !== undefined && Array.isArray(record.mimeTypes)
      ? record.mimeTypes : (root._openWithTypes[signature] ?? [])
    if (types.length > 0) {
      const next = Object.assign({}, root.controller.app.prefs.recentOpenWith ?? {})
      for (const type of types) {
        const stored = Array.isArray(next[type]) ? next[type] : []
        next[type] = [appId].concat(stored.filter(id => String(id) !== appId)).slice(0, 3)
      }
      const keys = Object.keys(next)
      while (keys.length > 32) delete next[keys.shift()]
      root.controller.app.setPref("recentOpenWith", next)
    }
    root._invalidateOpenWith(signature)
  }

  function _openOpenWithPicker(rows, pane) {
    const targets = root._openWithTargets(rows, pane)
    if (targets.length === 0) return
    const label = rows.length === 1
      ? String(rows[0]?.name ?? root._pathForIdentity(targets[0]))
      : rows.length + " items"
    const signature = root._identitySignature(targets)
    const record = root._openWithRecord(signature)
    const recommended = record && Array.isArray(record.apps)
      ? record.apps.map(app => String(app?.id ?? "")) : []
    openWithPicker.open({ paths: targets, label: label, recommended: recommended })
    // The entry is clickable while the first answer is still in flight. When
    // that happens, resolve here and hand the categories to the open card.
    if (record === undefined)
      root._resolveOpenWith(rows, pane, fresh => openWithPicker.setRecommended(
        (Array.isArray(fresh?.apps) ? fresh.apps : []).map(app => String(app?.id ?? ""))))
  }

  // The backend launches through GIO, so keyed paths keep their raw bytes and
  // the application's Exec field codes are expanded by the desktop entry
  // implementation. A failure is reported, never swallowed.
  function _launchOpenWith(targets, appId, appName) {
    if (appId === "" || targets.length === 0) return
    // Normalize any display-path caller to the same keyed signature the menu
    // and picker use. History is keyed by that signature, not by whichever
    // representation happened to reach the launcher.
    const normalized = targets.map(value => root._keyedArg(value))
    const name = appName !== "" ? appName : "the application"
    root._request("openWith", { paths: normalized, appId: appId }, () => {
      root._rememberOpenWith(normalized, appId)
    }, error => {
      root._showNotice(String(error.message ?? ("Could not open with " + name)), true)
    })
  }

  // Folder opening actions travel as one group. Their payloads and enabled
  // conditions stay on the children, so consolidation changes where they are
  // reached, not what any of them does.
  function _openInEntry(actions) {
    return { label: "Open in", icon: "file-folder", payload: "openIn",
      cascade: actions }
  }

  // The wallpaper service takes one local image whose extension is in the
  // shared ImageExts table, the same static formats the wallpaper and its
  // picker decode. Remote URIs, Trash and root-mode rows resolve to paths the
  // daemon cannot read, so those rows do not offer the action.
  function _wallpaperPath(row, split) {
    if (!row || row.isDir === true || row.broken === true) return ""
    if (root.trashOpen) return ""
    if (split ? root.splitRootBrowseActive : root.rootBrowseActive) return ""
    const path = String(row.path ?? "")
    if (path === "" || path.charAt(0) !== "/" || root._isRemoteUri(path)) return ""
    if (row.kind === "device" || path.startsWith("/dev/")) return ""
    return ImageExts.ok(String(row.name ?? path)) ? path : ""
  }

  function _setAsWallpaper(row, split) {
    const path = root._wallpaperPath(row, split === true)
    if (path === "") return false
    if (!VbHost.setWallpaper(path)) {
      root._showNotice("Could not set the wallpaper", true)
      return false
    }
    return true
  }

  // Git actions are reachable from the context menu regardless of the Show
  // Git signs preference: the backend always annotates rows, and only the
  // visual indicators obey the toggle.
  function _gitTargetRows(target) {
    return target && Array.isArray(target.rows) ? target.rows : []
  }

  function _gitMenuEntries(selected, pane) {
    if (!Array.isArray(selected)) return []
    const split = pane === "split"
    if (split) {
      if (!root.splitOpen || root.splitRootBrowseActive || root._isRemoteUri(root.splitDir))
        return []
    } else if (root.trashOpen || root.rootBrowseActive || root._isRemoteUri(root.dir)) {
      return []
    }
    const inRepo = split ? root.splitDirInGitRepo : root.dirInGitRepo
    if (inRepo !== true) return []
    let canStage = false
    let canUnstage = false
    let canRestore = false
    let canDiscard = false
    for (let i = 0; i < selected.length; i++) {
      const row = selected[i]
      if (!row) continue
      const staged = Number(row.gitStaged ?? 0)
      const unstaged = Number(row.gitUnstaged ?? 0)
      if (unstaged !== 0) canStage = true
      if (staged !== 0) canUnstage = true
      if ((unstaged & (2 | 4 | 8)) !== 0) canRestore = true
      if ((staged | unstaged) !== 0) canDiscard = true
    }
    const folderRows = split ? root._splitViewModelRows : root._viewModelRows
    const summary = root._gitSummary(folderRows)
    const folderHasStaged = summary.staged > 0
    const folderHasUnstaged = summary.unstaged > 0 || summary.untracked > 0
    const folderHasRestorable = Array.isArray(folderRows) && folderRows.some(row =>
      (Number(row?.gitUnstaged ?? 0) & (2 | 4 | 8)) !== 0)
    const folderHasChanges = folderHasStaged || folderHasUnstaged || summary.conflicts > 0
    const entries = []
    if (canStage)
      entries.push({ label: "Stage", icon: "git-branch-plus", payload: "gitStage" })
    if (canUnstage)
      entries.push({ label: "Unstage", icon: "git-branch-minus", payload: "gitUnstage" })
    if (canRestore)
      entries.push({ label: "Restore\u2026", icon: "undo-2", payload: "gitRestore" })
    if (canDiscard)
      entries.push({ label: "Discard Changes\u2026", icon: "rotate-ccw",
        iconColor: "red", payload: "gitDiscard" })
    if (entries.length > 0) entries.push({ separator: true })
    entries.push({ label: "Stage All Changes", icon: "git-branch-plus", payload: "gitStageAll",
      enabled: folderHasUnstaged,
      disabledTip: folderHasUnstaged ? "" : "No unstaged changes in this folder" })
    entries.push({ label: "Unstage All Changes", icon: "git-branch-minus", payload: "gitUnstageAll",
      enabled: folderHasStaged,
      disabledTip: folderHasStaged ? "" : "No staged changes in this folder" })
    entries.push({ label: "Restore All Changes\u2026", icon: "undo-2",
      payload: "gitRestoreAll", enabled: folderHasRestorable,
      disabledTip: folderHasRestorable ? "" : "No restorable unstaged changes in this folder" })
    entries.push({ label: "Discard All Changes\u2026", icon: "rotate-ccw",
      iconColor: "red", payload: "gitDiscardAll", enabled: folderHasChanges,
      disabledTip: folderHasChanges ? "" : "No changes in this folder" })
    entries.push({ separator: true })
    entries.push({ label: "Refresh Git Status", icon: "refresh-cw", payload: "gitRefresh" })
    return entries
  }

  function _gitMenuEntry(selected, pane) {
    const entries = root._gitMenuEntries(selected, pane)
    if (entries.length === 0) return null
    return { label: "Git", icon: "git-branch", cascade: entries }
  }

  function _gitSummary(rows) {
    let staged = 0
    let unstaged = 0
    let untracked = 0
    let conflicts = 0
    if (!Array.isArray(rows)) return { staged: staged, unstaged: unstaged,
      untracked: untracked, conflicts: conflicts }
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]
      if (!row) continue
      const stagedMask = Number(row.gitStaged ?? 0)
      const unstagedMask = Number(row.gitUnstaged ?? 0)
      if (stagedMask !== 0) staged++
      if ((unstagedMask & ~32) !== 0 || (unstagedMask & 1) !== 0) unstaged++
      if ((unstagedMask & 32) !== 0) untracked++
      if ((unstagedMask & 1) !== 0) conflicts++
    }
    return { staged: staged, unstaged: unstaged, untracked: untracked,
      conflicts: conflicts }
  }

  function _refreshGitPanes(pane) {
    if (pane === "split") {
      if (root.splitOpen && root.splitDir !== "")
        root._loadSplitDir(root.splitDir, false, undefined, true)
    } else if (!root.trashOpen && root.dir !== "") {
      root._loadDir(false, true)
    }
  }

  function _gitActionPaths(rows) {
    const paths = []
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i]
      if (!row) continue
      const identity = String(row.pathKey || row.path || "")
      if (identity !== "") paths.push(root._keyedArg(identity))
    }
    return paths
  }

  function _sendGitAction(command, rows, pane) {
    const directory = pane === "split" ? root.splitDir : root.dir
    if (directory === "" || !Array.isArray(rows) || rows.length === 0) return
    const paths = root._gitActionPaths(rows)
    if (paths.length === 0) return
    root._request(command, { root: directory, paths: paths }, result => {
      root._refreshGitPanes(pane)
    }, error => root._showNotice(
      String(error.message ?? "Could not complete the Git action"), true))
  }

  function _sendGitAllAction(command, pane) {
    const directory = pane === "split" ? root.splitDir : root.dir
    if (directory === "") return
    root._request(command + "All", { root: directory }, result => {
      root._refreshGitPanes(pane)
    }, error => root._showNotice(
      String(error.message ?? "Could not complete the Git action"), true))
  }

  function _confirmGitDiscard(rows, pane, all) {
    const directory = pane === "split" ? root.splitDir : root.dir
    if (directory === "") return
    const selected = Array.isArray(rows) ? rows : []
    if (!all && selected.length === 0) return
    const accent = String(Ui.solid("accent"))
    const one = !all && selected.length === 1
    const target = all
      ? Listing.escapeHtml(FilePickerModel.basename(directory) || directory)
      : one ? Listing.escapeHtml(String(selected[0].name ?? ""))
      : selected.length + " selected items"
    const summaryRows = all
      ? (pane === "split" ? root._splitViewModelRows : root._viewModelRows)
      : selected
    const summary = root._gitSummary(summaryRows)
    const lines = []
    if (summary.staged > 0) lines.push({ label: "Staged", value: String(summary.staged) })
    if (summary.unstaged > 0) lines.push({ label: "Unstaged", value: String(summary.unstaged) })
    if (summary.untracked > 0) lines.push({ label: "Untracked", value: String(summary.untracked) })
    if (summary.conflicts > 0) lines.push({ label: "Conflicts", value: String(summary.conflicts) })
    root.prompt = {
      kind: "gitDiscard",
      title: "Discard Git changes",
      message: "Discard all Git changes in <u><font color=\"" + accent + "\">"
        + target + "</font></u>? This cannot be undone.",
      messageFormat: "rich",
      lines: lines,
      input: false,
      danger: true,
      accept: "Discard",
      gitRows: selected.slice(),
      gitPane: pane === "split" ? "split" : "main",
      gitAll: all === true
    }
    root.promptValue = ""
    root.promptOpen = true
  }

  function _confirmGitRestore(rows, pane, all) {
    const directory = pane === "split" ? root.splitDir : root.dir
    if (directory === "") return
    const selected = Array.isArray(rows) ? rows : []
    if (!all && selected.length === 0) return
    const accent = String(Ui.solid("accent"))
    const one = !all && selected.length === 1
    const target = all
      ? Listing.escapeHtml(FilePickerModel.basename(directory) || directory)
      : one ? Listing.escapeHtml(String(selected[0].name ?? ""))
      : selected.length + " selected items"
    const summaryRows = all
      ? (pane === "split" ? root._splitViewModelRows : root._viewModelRows)
      : selected
    const summary = root._gitSummary(summaryRows)
    root.prompt = {
      kind: "gitRestore",
      title: "Restore Git changes",
      message: "Restore <u><font color=\"" + accent + "\">" + target
        + "</font></u> from the Git index? This cannot be undone.",
      messageFormat: "rich",
      lines: [{ label: "Unstaged", value: String(summary.unstaged) }],
      input: false,
      danger: true,
      accept: "Restore",
      gitRows: selected.slice(),
      gitPane: pane === "split" ? "split" : "main",
      gitAll: all === true
    }
    root.promptValue = ""
    root.promptOpen = true
  }

  function _activateGitAction(payload, target) {
    const pane = target?.pane === "split" ? "split" : "main"
    const rows = root._gitTargetRows(target)
    if (payload === "gitDiscard") {
      root._confirmGitDiscard(rows, pane, false)
      return
    }
    if (payload === "gitDiscardAll") {
      root._confirmGitDiscard([], pane, true)
      return
    }
    if (payload === "gitRestore") {
      root._confirmGitRestore(rows, pane, false)
      return
    }
    if (payload === "gitRestoreAll") {
      root._confirmGitRestore([], pane, true)
      return
    }
    if (payload === "gitStageAll") {
      root._sendGitAllAction("gitStage", pane)
      return
    }
    if (payload === "gitUnstageAll") {
      root._sendGitAllAction("gitUnstage", pane)
      return
    }
    if (payload === "gitRefresh") {
      const directory = pane === "split" ? root.splitDir : root.dir
      if (directory === "") return
      root._requestGitSigns(directory, pane === "split", false, result => {
        if (result?.available === true) root._showNotice("Git status refreshed")
        else root._showNotice("Could not refresh Git status", true)
      }, error => root._showNotice(
        String(error?.message ?? "Could not refresh Git status"), true))
      return
    }
    if (payload === "gitStage" || payload === "gitUnstage") {
      if (rows.length === 0) return
      root._sendGitAction(payload, rows, pane)
    }
  }

  function _rowEntry() {
    const selected = root._selectedRows
    const one = selected.length === 1
    const row = selected[0]
    const entries = []
    if (root._isRemoteUri(root.dir)) {
      let files = 0
      for (let i = 0; i < selected.length; i++) {
        if (selected[i].isDir !== true) files++
      }
      if (one || files > 0) {
        entries.push({
          label: one ? "Open" : "Open " + files + (files === 1 ? " file" : " files"),
          icon: one && row.isDir === true ? "file-folder" : "file",
          payload: "open"
        })
      }
      if (root.searchOpen && one && row.isDir !== true) {
        entries.push({ label: "Open target path", icon: "file-folder",
          payload: "openTargetPath" })
      }
      if (one && row.isDir === true) {
        entries.push({ separator: true })
        entries.push(root._openInEntry([
          { label: "Open in New Tab", icon: "file-folder", payload: "openNewTab" },
          { label: "Open in Split View", icon: "split-mode",
            payload: "openSplit", enabled: !root.splitOpen }
        ]))
      }
      entries.push({ separator: true })
      entries.push({ label: selected.length > 1 ? "Copy All Paths" : "Copy Path",
        icon: "text-input", payload: "copyPath" })
      entries.push({ label: "Select All", icon: "selection", payload: "selectAll" })
      entries.push({ separator: true })
      // A phone or camera has no Trash, so a writable remote folder deletes
      // its entries directly. The backend owns the recursive GIO walk.
      entries.push({ label: "Delete Permanently", icon: "trash", iconColor: "red",
        payload: "delete" })
      entries.push({ separator: true })
      entries.push({ label: "Properties", icon: "info", payload: "properties" })
      return root._disableRowMenuOps(entries, selected, row)
    }
    let fileCount = 0
    for (let i = 0; i < selected.length; i++) {
      if (selected[i].isDir !== true) fileCount++
    }
    // Open is a file action in a multi-selection. A group of folders cannot be
    // opened in one window, so offering "Open 20 items" there only did nothing.
    if (one || fileCount > 0) {
      entries.push({
        label: one ? "Open" : "Open " + fileCount + (fileCount === 1 ? " file" : " files"),
        icon: one && row.isDir === true ? "file-folder" : "file",
        iconSource: root._openWithRowIcon(selected, "main"),
        payload: "open"
      })
    }
    const openWith = root._openWithEntry(selected, "main")
    if (openWith !== null) entries.push(openWith)
    const printEntries = root._printMenuEntries(selected, "main")
    if (printEntries !== null && printEntries.length > 0) {
      entries.push({ separator: true })
      entries.push(...printEntries)
    }
    const gitMenu = root._gitMenuEntry(selected, "main")
    if (gitMenu !== null) entries.push(gitMenu)
    if (one && root._wallpaperPath(row, false) !== "") {
      entries.push({ label: "Set as wallpaper", icon: "image",
        payload: "setWallpaper" })
    }
    // A search result is shown under its parent path, not inside it, so a
    // file offers a second way to open the folder that contains it.
    if (root.searchOpen && one && row.isDir !== true) {
      entries.push({ label: "Open target path", icon: "file-folder",
        payload: "openTargetPath" })
    }
    // A file has no folder actions at all: a dimmed row that can never run
    // is worse than a shorter menu, so folders-only entries are omitted
    // rather than disabled.
    if (one && row.isDir === true) {
      entries.push({ separator: true })
      const openIn = [
        { label: "Open in New Tab", icon: "file-folder", payload: "openNewTab" },
        { label: "Open in Split View", icon: "split-mode",
          payload: "openSplit", enabled: !root.splitOpen }
      ]
      if (!root.rootBrowseActive)
        openIn.push({ label: "Open in Terminal", icon: "tui", payload: "terminal" })
      entries.push(root._openInEntry(openIn))
      if (!root.rootBrowseActive) {
        // Root mode and the bookmark action are root rows in the same
        // uninterrupted folder section as Open in, not children of it.
        entries.push({ label: "Open as Root", icon: "lock", payload: "rootBrowse" })
        if (root.bookmarksStore.isBookmarked(String(row.path ?? ""))) {
          entries.push({ label: "Remove from bookmarks", icon: "star-filled",
            payload: "removeBookmarkPath" })
        } else {
          entries.push({ label: "Move to bookmarks", icon: "star",
            payload: "addBookmark" })
        }
      }
    }
    if (entries.length > 0) entries.push({ separator: true })
    entries.push({ label: "Cut", icon: "scissors", payload: "cut" })
    entries.push({ label: "Copy", icon: "copy", payload: "copy" })
    entries.push({ label: "Paste", icon: "clipboard", payload: "paste",
      enabled: root.canCreateHere && root.canPaste,
      disabledTip: root.canCreateHere ? "" : root.createBlockReason })
    if (root.splitOpen && !root.trashOpen && !root.rootBrowseActive) {
      entries.push({ separator: true })
      entries.push({ label: "Copy to Right Pane", icon: "copy",
        payload: "copyToRight", enabled: root.splitDirWritable })
      entries.push({ label: "Move to Right Pane", icon: "scissors",
        payload: "moveToRight", enabled: root.splitDirWritable })
    }
    entries.push({ separator: true })
    entries.push({ label: selected.length > 1 ? "Copy All Paths" : "Copy Path",
      icon: "text-input", payload: "copyPath" })
    entries.push({ label: "Select All", icon: "selection", payload: "selectAll" })
    entries.push({ separator: true })
    // Rename and Bulk Rename share one row-menu slot and switch by context:
    // one selected entry renames inline, a multiple selection opens the bulk
    // surface instead of dimming Rename beside a second action. A mixed
    // selection, or a place where the batch cannot run, keeps the single
    // Bulk Rename entry and dims it.
    if (one) {
      entries.push({ label: "Rename", icon: "pencil", payload: "rename" })
    } else {
      entries.push({ label: "Bulk Rename\u2026", icon: "pencil", payload: "bulkRename",
        enabled: root._bulkRenameAllowed("main", true) })
    }
    entries.push({ label: "Duplicate", icon: "copy", payload: "duplicate" })
    entries.push(...root._archiveEntries(selected, root.rootBrowseActive))
    entries.push({ separator: true })
    // Root browsing has no user Trash: deletion there is permanent.
    if (!root.rootBrowseActive)
      entries.push({ label: "Move to Trash", icon: "trash", payload: "trash" })
    entries.push({ label: "Delete Permanently", icon: "trash", iconColor: "red", payload: "delete" })
    if (root._shredAllowed(selected, false))
      entries.push({ label: "Shred", icon: "shredder", iconColor: "red", payload: "shred" })
    entries.push({ separator: true })
    entries.push({ label: "Properties", icon: "info", payload: "properties" })
    return root._disableRowMenuOps(entries, selected, row)
  }

  function _trashRowEntry() {
    const selected = root._selectedRows
    const one = selected.length === 1
    const entries = [
      { label: one ? "Restore" : "Restore " + selected.length + " items",
        icon: "rotate-ccw", payload: "restore" },
      { separator: true },
      { label: "Copy Original Path", icon: "text-input", payload: "copyPath" },
      { separator: true },
      { label: "Delete Permanently", icon: "trash", iconColor: "red", payload: "delete" }
    ]
    // A single item has one original folder to open. A multi-selection has
    // as many folders as items (and restoring them is the other action), so
    // the entry only exists for exactly one row.
    if (one) {
      entries.splice(2, 0, { label: "Open Original Location", icon: "file-folder",
        payload: "openOriginal", enabled: true })
    }
    return entries
  }

  // Whether the original folder still exists is a filesystem fact, so it is
  // answered by the same stat that guards navigation. The menu opens at once
  // and the row is disabled with the reason once the reply lands; a closed
  // menu is never patched by a stale answer.
  property int _originalLocationGen: 0

  function _checkOriginalLocation(row) {
    const generation = ++root._originalLocationGen
    const folder = String(row?.originalPath ?? "") !== ""
      ? FilePickerModel.parentPath(String(row.originalPath)) : ""
    if (folder === "") {
      root._patchOriginalLocation(false, "This item has no original folder")
      return
    }
    root._request("stat", { path: folder, countChildren: false,
      replaceKey: "originalLocation" }, result => {
      if (generation !== root._originalLocationGen || !root.menuOpen) return
      if (result.isDir !== true) {
        root._patchOriginalLocation(false, "The original folder no longer exists")
      } else if (result.readable === false || result.executable === false) {
        root._patchOriginalLocation(false, "The original folder cannot be opened")
      }
    }, error => {
      if (generation !== root._originalLocationGen || !root.menuOpen) return
      root._patchOriginalLocation(false,
        String(error.message ?? "The original folder cannot be opened"))
    })
  }

  function _patchOriginalLocation(enabled, reason) {
    if (!root.menuOpen) return
    root._menuEntries = root._menuEntries.map(entry => entry.payload === "openOriginal"
      ? Object.assign({}, entry, { enabled: enabled, disabledTip: reason }) : entry)
  }

  function _openOriginalLocation() {
    const selected = root._selectedRows
    if (!root.trashOpen || selected.length !== 1) return
    const folder = FilePickerModel.parentPath(String(selected[0].originalPath ?? ""))
    if (folder === "") return
    // Ordinary navigation: it runs the same permission handling and failure
    // notice as every other folder open, and it never touches the trash item.
    root._navigate(folder, true)
  }

  function _emptyMenuEntries() {
    if (root.trashOpen) {
      return [
        { label: "Restore All", icon: "rotate-ccw", payload: "restoreAll",
          enabled: root.trashHasItems },
        { separator: true },
        { label: "Empty Trash", icon: "trash", iconColor: "red",
          payload: "emptyTrash", enabled: root.trashHasItems },
        { separator: true },
        { label: "Select All", icon: "selection", payload: "selectAll" },
        { separator: true },
        { label: "Sort by", icon: "sort", cascade: root._sortCascadeEntries("main") },
        { label: "Group by", icon: "group", cascade: root._groupCascadeEntries("main") }
      ]
    }
    if (root.rootBrowseActive) {
      return [
        root._createMenuEntries(false),
        { label: "Paste", icon: "clipboard", payload: "paste",
          enabled: root.canCreateHere && root.canPaste,
          disabledTip: root.canCreateHere ? "" : root.createBlockReason },
        { label: "Bulk Rename\u2026", icon: "pencil", payload: "bulkRename",
          enabled: root._bulkRenameAllowed("main", false) },
        { separator: true },
        root._openInEntry([
          { label: "Open in New Tab", icon: "file-folder", payload: "openNewTab" },
          { label: "Open in Split View", icon: "split-mode",
            payload: "openSplit", enabled: !root.splitOpen }
        ]),
        { separator: true },
        { label: "Copy Path", icon: "text-input", payload: "copyCurrentPath" },
        { label: "Select All", icon: "selection", payload: "selectAll" },
        { separator: true },
        { label: "Sort by", icon: "sort", cascade: root._sortCascadeEntries("main") },
        { label: "Group by", icon: "group", cascade: root._groupCascadeEntries("main") },
        { separator: true },
        { label: "Properties", icon: "info", payload: "folderProperties" }
      ]
    }
    return [
      root._createMenuEntries(false),
      { label: "Paste", icon: "clipboard", payload: "paste",
        enabled: root.canCreateHere && root.canPaste,
        disabledTip: root.canCreateHere ? "" : root.createBlockReason },
      { label: "Bulk Rename\u2026", icon: "pencil", payload: "bulkRename",
        enabled: root._bulkRenameAllowed("main", false) },
      { separator: true },
      root._openInEntry([
        { label: "Open in New Tab", icon: "file-folder", payload: "openNewTab" },
        { label: "Open in Split View", icon: "split-mode",
          payload: "openSplit", enabled: !root.splitOpen },
        { label: "Open in Terminal", icon: "tui", payload: "terminal",
          enabled: !root._isRemoteUri(root.dir) }
      ]),
      { label: "Open as Root", icon: "lock", payload: "rootBrowse",
        enabled: !root._isRemoteUri(root.dir) },
      ...(root._gitMenuEntry([], "main") !== null ? [root._gitMenuEntry([], "main")] : []),
      { separator: true },
      { label: "Copy Path", icon: "text-input", payload: "copyCurrentPath" },
      { label: "Select All", icon: "selection", payload: "selectAll" },
      { separator: true },
      { label: "Sort by", icon: "sort", cascade: root._sortCascadeEntries("main") },
      { label: "Group by", icon: "group", cascade: root._groupCascadeEntries("main") },
      { separator: true },
      { label: "Properties", icon: "info", payload: "folderProperties" }
    ]
  }

  // Keyboard context menus have no pointer to anchor to, so they open on the
  // selected row when it is realized and on the pane otherwise.
  function _keyboardMenuPoint(split, rows, selected) {
    const mode = split ? root.splitViewMode : root.mainViewMode
    const view = root._viewForMode(mode, split)
    const row = selected.length > 0 ? selected[0] : null
    let index = -1
    if (row !== null) {
      for (let i = 0; i < rows.length; i++) {
        if (rows[i].path === row.path) { index = i; break }
      }
    }
    const displayIndex = index >= 0 ? root._displayRowIndex(index, split) : -1
    let item = null
    if (view && displayIndex >= 0) {
      if (root._paneGroupedGrid(split) && mode !== "details") {
        const chunkIndex = root._groupedChunkForDisplay(displayIndex, split)
        item = chunkIndex >= 0 ? view.itemAtIndex(chunkIndex) : null
      } else {
        item = view.itemAtIndex(displayIndex)
      }
    }
    const anchor = item
      ? item.mapToItem(content, item.width / 2, item.height / 2)
      : view !== null && view !== undefined
        ? view.mapToItem(content, view.width / 2, view.height / 2) : null
    return anchor ?? { x: content.width / 2, y: content.height / 2 }
  }

  function _openKeyboardMenu() {
    if (root.modalActive || root.renamingPath !== "" || root.pathEditing) return false
    const split = root.splitFocused
    const rows = split ? root.splitRows : root.rows
    const selected = root._selectionRows(split)
    const point = root._keyboardMenuPoint(split, rows, selected)
    if (selected.length === 0) {
      if (split) root._openSplitEmptyMenu(point)
      else root._openEmptyMenu(point)
      return true
    }
    if (split) root._openSplitRowMenu(selected[0], point)
    else root._openRowMenu(selected[0], point)
    return true
  }

  function _openRowMenu(row, point) {
    if (!row) return
    root._refreshPrintStatus()
    if (!root._selectionContainsRow(row, false)) {
      if (root.treeActive) {
        root._selectRowObject(row, false)
      } else {
        for (let i = 0; i < root.rows.length; i++) {
          if (root.rows[i].path === row.path) {
            root._selectIndex(i, 0, true)
            break
          }
        }
      }
    }
    root._menuTarget = { kind: "rows", rows: root._selectionRows(false), row: row }
    root._menuEntries = root.trashOpen ? root._trashRowEntry() : root._rowEntry()
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
    if (!root.trashOpen) root._resolveOpenWith(root._menuTarget.rows, "main")
    root._checkEntryCapabilities()
    root._checkExtractHere()
    if (root.trashOpen && root._selectedRows.length === 1)
      root._checkOriginalLocation(row)
  }

  function _openEmptyMenu(point) {
    root._menuTarget = { kind: "empty" }
    root._menuEntries = root._emptyMenuEntries()
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  function _openSplitRowMenu(row, point) {
    if (!row) return
    root._refreshPrintStatus()
    root.activePane = "split"
    if (!root._selectionContainsRow(row, true)) {
      if (root.splitTreeActive) {
        root._selectRowObject(row, true)
      } else {
        for (let i = 0; i < root.splitRows.length; i++) {
          if (root.splitRows[i].path === row.path) {
            root._selectSplitIndex(i, 0, true)
            break
          }
        }
      }
    }
    root._menuTarget = { kind: "splitRows", rows: root._selectionRows(true),
      row: row, pane: "split" }
    root._menuEntries = root._splitRowEntry()
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
    root._resolveOpenWith(root._menuTarget.rows, "split")
    root._checkEntryCapabilities()
    root._checkExtractHere()
  }

  function _openSplitEmptyMenu(point) {
    root.activePane = "split"
    root._menuTarget = { kind: "splitEmpty", pane: "split" }
    root._menuEntries = root._splitEmptyMenuEntries()
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  function _splitRowEntry() {
    const selected = root.splitSelectedRows
    const one = selected.length === 1
    const row = selected[0]
    const elevated = root.splitRootBrowseActive
    const entries = []
    let fileCount = 0
    for (let i = 0; i < selected.length; i++) {
      if (selected[i].isDir !== true) fileCount++
    }
    if (root._isRemoteUri(root.splitDir)) {
      if (one || fileCount > 0) {
        entries.push({ label: one ? "Open" : "Open " + fileCount
          + (fileCount === 1 ? " file" : " files"), icon: "file",
          payload: "splitOpen" })
      }
      if (root.splitSearchOpen && one && row.isDir !== true) {
        entries.push({ label: "Open target path", icon: "file-folder",
          payload: "splitOpenTargetPath" })
      }
      if (one && row.isDir === true) {
        entries.push({ separator: true })
        entries.push(root._openInEntry([
          { label: "Open in New Tab", icon: "file-folder",
            payload: "splitOpenNewTab" }
        ]))
      }
      entries.push({ separator: true })
      entries.push({ label: selected.length > 1 ? "Copy All Paths" : "Copy Path",
        icon: "text-input", payload: "splitCopyPath" })
      entries.push({ label: "Select All", icon: "selection", payload: "splitSelectAll" })
      entries.push({ separator: true })
      entries.push({ label: "Delete Permanently", icon: "trash", iconColor: "red",
        payload: "splitDelete" })
      entries.push({ separator: true })
      entries.push({ label: "Properties", icon: "info", payload: "splitProperties" })
      return root._disableRowMenuOps(entries, selected, row)
    }
    if (one || fileCount > 0) {
      entries.push({ label: one ? "Open" : "Open " + fileCount
        + (fileCount === 1 ? " file" : " files"), icon: "file",
        iconSource: root._openWithRowIcon(selected, "split"),
        payload: "splitOpen" })
    }
    const openWith = root._openWithEntry(selected, "split")
    if (openWith !== null) entries.push(openWith)
    const printEntries = root._printMenuEntries(selected, "split")
    if (printEntries !== null && printEntries.length > 0) {
      entries.push({ separator: true })
      entries.push(...printEntries)
    }
    const gitMenu = root._gitMenuEntry(selected, "split")
    if (gitMenu !== null) entries.push(gitMenu)
    if (one && root._wallpaperPath(row, true) !== "") {
      entries.push({ label: "Set as wallpaper", icon: "image",
        payload: "splitSetWallpaper" })
    }
    if (root.splitSearchOpen && one && row.isDir !== true) {
      entries.push({ label: "Open target path", icon: "file-folder",
        payload: "splitOpenTargetPath" })
    }
    if (one && row.isDir === true) {
      entries.push({ separator: true })
      const openIn = [
        { label: "Open in New Tab", icon: "file-folder",
          payload: "splitOpenNewTab" }
      ]
      // The admin view is a private virtual path: a terminal and a local
      // bookmark cannot point at it. Only an unprivileged split tab offers
      // those actions, plus its own way into root mode.
      if (!elevated)
        openIn.push({ label: "Open in Terminal", icon: "tui",
          payload: "splitOpenTerminal" })
      entries.push(root._openInEntry(openIn))
      if (!elevated) {
        entries.push({ label: "Open as Root", icon: "lock",
          payload: "splitRootBrowse" })
        entries.push({ label: root.bookmarksStore.isBookmarked(String(row.path ?? ""))
          ? "Remove from bookmarks" : "Move to bookmarks",
          icon: root.bookmarksStore.isBookmarked(String(row.path ?? "")) ? "star-filled" : "star",
          payload: root.bookmarksStore.isBookmarked(String(row.path ?? ""))
            ? "removeBookmarkPath" : "addBookmark" })
      }
    }
    if (entries.length > 0) entries.push({ separator: true })
    entries.push({ label: "Copy to Left Pane", icon: "copy",
      payload: "splitCopyOther", enabled: !root.trashOpen })
    entries.push({ label: "Move to Left Pane", icon: "scissors",
      payload: "splitMoveOther", enabled: !root.trashOpen })
    entries.push({ separator: true })
    entries.push({ label: "Cut", icon: "scissors", payload: "splitCut" })
    entries.push({ label: "Copy", icon: "copy", payload: "splitCopy" })
    entries.push({ label: "Paste", icon: "clipboard", payload: "splitPaste",
      enabled: root.canPaste && root.splitDirWritable,
      disabledTip: root.splitDirWritable ? "" : root.splitCreateBlockReason })
    entries.push({ separator: true })
    entries.push({ label: selected.length > 1 ? "Copy All Paths" : "Copy Path",
      icon: "text-input", payload: "splitCopyPath" })
    entries.push({ label: "Select All", icon: "selection", payload: "splitSelectAll" })
    entries.push({ separator: true })
    let splitHomogeneous = selected.length > 1
    let splitFiles = 0
    let splitFolders = 0
    for (const row of selected) {
      if (row?.isDir === true) splitFolders++
      else splitFiles++
    }
    if (splitFiles > 0 && splitFolders > 0) splitHomogeneous = false
    if (splitHomogeneous && !root.trashOpen && !root.splitRootBrowseActive
        && !(root.splitSearchOpen && root.splitQueryMode === "search")
        && !root._isRemoteUri(root.splitDir))
      entries.push({ label: "Bulk Rename\u2026", icon: "pencil", payload: "splitBulkRename",
        enabled: root._bulkRenameAllowed("split", true) })
    entries.push({ label: "Duplicate", icon: "copy", payload: "splitDuplicate" })
    entries.push(...root._archiveEntries(selected, elevated))
    entries.push({ separator: true })
    // The admin view has no user Trash, so delete there is permanent.
    if (!elevated)
      entries.push({ label: "Move to Trash", icon: "trash", payload: "splitTrash" })
    entries.push({ label: "Delete Permanently", icon: "trash", iconColor: "red",
      payload: "splitDelete" })
    if (root._shredAllowed(selected, true))
      entries.push({ label: "Shred", icon: "shredder", iconColor: "red", payload: "splitShred" })
    entries.push({ separator: true })
    entries.push({ label: "Properties", icon: "info", payload: "splitProperties" })
    return root._disableRowMenuOps(entries, selected, row)
  }

  function _splitEmptyMenuEntries() {
    const remote = root._isRemoteUri(root.splitDir)
    const elevated = root.splitRootBrowseActive
    const entries = [
      root._createMenuEntries(true),
      { label: "Paste", icon: "clipboard", payload: "splitPaste",
        enabled: root.splitDirWritable && root.canPaste,
        disabledTip: root.splitDirWritable ? "" : root.splitCreateBlockReason },
      { label: "Bulk Rename\u2026", icon: "pencil", payload: "splitBulkRename",
        enabled: root._bulkRenameAllowed("split", false) },
      { separator: true },
      root._openInEntry([
        { label: "Open in New Tab", icon: "file-folder", payload: "splitOpenNewTab" },
        { label: "Open in Terminal", icon: "tui", payload: "splitOpenTerminal",
          enabled: !remote && !elevated }
      ]),
      { label: "Open as Root", icon: "lock", payload: "splitRootBrowse",
        enabled: !remote && !elevated },
      ...(root._gitMenuEntry([], "split") !== null ? [root._gitMenuEntry([], "split")] : []),
      { separator: true },
      { label: "Copy Path", icon: "text-input", payload: "splitCopyCurrentPath" },
      { label: "Select All", icon: "selection", payload: "splitSelectAll" },
      { separator: true },
      { label: "Sort by", icon: "sort", cascade: root._sortCascadeEntries("split") },
      { label: "Group by", icon: "group", cascade: root._groupCascadeEntries("split") },
      { separator: true },
      { label: "Properties", icon: "info", payload: "splitFolderProperties" }
    ]
    return entries
  }

  function _splitOpenSelection() {
    const selected = root.splitSelectedRows.slice()
    if (selected.length === 0) return
    if (selected.length > 1) {
      const files = []
      for (let i = 0; i < selected.length; i++) {
        if (selected[i].isDir !== true) files.push(root._rowIdentity(selected[i]))
      }
      if (files.length > 0) root._openFiles(files)
      return
    }
    root._activateSplitRow(selected[0])
  }

  function _splitCopySelection(cut) {
    if (root.splitSelectedPaths.length === 0) return
    root.clipboardPaths = root.splitSelectedPaths.slice()
    root.clipboardKeys = root._selectionIdentities(true)
    root.clipboardCut = cut
    // Admin paths only exist inside this backend process; the internal
    // clipboard still pastes them, but other applications cannot open them.
    if (!root.splitRootBrowseActive)
      root._offerFilesToSystemClipboard(root.clipboardPaths)
  }

  function _splitCopyPath() {
    if (root.splitSelectedRows.length === 0) {
      root._showNotice("Select an entry first")
      return
    }
    const paths = []
    for (let i = 0; i < root.splitSelectedRows.length; i++)
      paths.push(root._displayPath(String(root.splitSelectedRows[i].path ?? ""),
        root._splitRootBrowsePath))
    Quickshell.clipboardText = paths.join("\n")
    root._showNotice(paths.length === 1 ? "Copied path"
      : "Copied " + paths.length + " paths")
  }

  function _splitCopyToMain(cut) {
    if (root.splitSelectedPaths.length === 0 || root.trashOpen) return
    const destination = root.dir
    if (destination === "" || destination === "trash:") return
    for (let i = 0; i < root.splitSelectedPaths.length; i++) {
      if (root._pathNestsIn(root.splitSelectedPaths[i], destination)) {
        root._showNotice("A folder cannot be moved into itself", true)
        return
      }
    }
    root._runTransfer(root._selectionIdentities(true), destination, cut === true)
  }

  function _mainCopyToSplit(cut) {
    if (!root.splitOpen || root.selectedPaths.length === 0
        || root.trashOpen || root.rootBrowseActive) return
    const destination = root.splitDir
    if (destination === "" || destination === "trash:") return
    if (!root.splitDirWritable) {
      root._showNotice(root.splitCreateBlockReason, true)
      return
    }
    for (let i = 0; i < root.selectedPaths.length; i++) {
      if (root._pathNestsIn(root.selectedPaths[i], destination)) {
        root._showNotice("A folder cannot be moved into itself", true)
        return
      }
    }
    root._runTransfer(root._selectionIdentities(false), destination, cut === true)
  }

  function _splitDuplicate() {
    if (root.splitSelectedPaths.length === 0 || root.splitDir === "") return
    root._runTransfer(root._selectionIdentities(true), root.splitDir, false, true)
  }

  function _splitPaste() {
    const targetRow = root._treePasteTarget(true)
    const destination = targetRow ? String(targetRow.path ?? "") : root.splitDir
    if (!root.canPaste || destination === "") return
    if (targetRow) {
      if (targetRow.writable === false) {
        root._showNotice("This folder is read-only", true)
        return
      }
    } else if (!root.splitDirWritable) {
      root._showNotice(root.splitCreateBlockReason, true)
      return
    }
    const sources = (root.clipboardKeys.length > 0
      ? root.clipboardKeys : root.clipboardPaths).slice()
    const cut = root.clipboardCut
    // The admin copy path already resolves conflicts and names its targets;
    // asking the normal conflict probe about a private virtual path fails.
    if (root.splitRootBrowseActive) {
      root._runTransfer(sources, destination, cut)
      return
    }
    root._request("conflicts", {
      sources: sources, destination: destination
    }, result => {
      const conflicts = Array.isArray(result.conflicts) ? result.conflicts : []
      if (conflicts.length === 0) {
        root._runTransfer(sources, destination, cut)
        return
      }
      root._showPasteConflict(sources, destination, cut, conflicts)
    }, error => {
      root._showNotice(error.message ?? "Could not check the destination", true)
    })
  }

  function _splitNewFolder() {
    if (!root.splitDirWritable) {
      root._showNotice(root.splitCreateBlockReason, true)
      return
    }
    root.prompt = {
      kind: "splitMkdir", title: "New Folder",
      message: "Enter a name for the new folder.", input: true,
      placeholder: "Folder name", accept: "Create"
    }
    root.promptValue = "New Folder"
    root.promptOpen = true
    root._focusCreatePrompt()
  }

  function _splitNewFile() {
    if (!root.splitDirWritable) {
      root._showNotice(root.splitCreateBlockReason, true)
      return
    }
    root.prompt = {
      kind: "splitNewfile", title: "New File",
      message: "Enter a name for the new empty file.", input: true,
      placeholder: "File name", accept: "Create"
    }
    root.promptValue = "New File"
    root.promptOpen = true
    root._focusCreatePrompt()
  }

  function _trashSplitSelection() {
    if (root.splitSelectedPaths.length === 0) return
    // Root browsing has no privileged trash location, and a remote device
    // has no user Trash at all.
    if (root.splitRootBrowseActive || root._isRemoteUri(root.splitDir)) {
      root._confirmSplitDelete()
      return
    }
    root._removeSelection("trash", true)
  }

  function _deleteSplitSelection() {
    root._removeSelection("delete", true)
  }

  function _confirmSplitDelete() {
    const selected = root.splitSelectedRows
    if (selected.length === 0) return
    const accent = String(Ui.solid("accent"))
    const target = selected.length === 1
      ? Listing.escapeHtml(selected[0].name) : selected.length + " selected items"
    root.prompt = {
      kind: "splitDelete", title: "Delete permanently",
      message: "Delete <u><font color=\"" + accent + "\">" + target
        + "</font></u> permanently? This cannot be undone.",
      messageFormat: "rich", input: false, danger: true, accept: "Delete"
    }
    root.promptValue = ""
    root.promptOpen = true
  }

  function _splitProperties() {
    const selected = root.splitSelectedRows
    if (selected.length === 0) return
    if (selected.length === 1) {
      root._showPropertiesFor(selected[0].path, root._splitRootBrowsePath, "split")
      return
    }
    let folders = 0
    let files = 0
    let bytes = 0
    for (let i = 0; i < selected.length; i++) {
      if (selected[i].isDir === true) folders++
      else {
        files++
        bytes += Number(selected[i].size) || 0
      }
    }
    root.prompt = {
      kind: "properties", title: "Properties",
      message: selected.length + " items selected", input: false,
      lines: [
        { label: "Selection", value: selected.length + " items" },
        { label: "Folders", value: String(folders) },
        { label: "Files", value: String(files) },
        { label: "Size", value: FilePickerModel.formatSize(bytes) + " (files)" },
        { label: "Location", value: root._displayPath(root.splitDir,
          root._splitRootBrowsePath) }
      ],
      accept: "Close"
    }
    root.promptOpen = true
  }

  function _splitRefresh() {
    if (root.splitDir === "") return
    root._loadSplitDir(root.splitDir, false)
  }

  // Split menus are pane-local: their actions read split rows and the split
  // directory, then refresh both views after a filesystem change. Keeping this
  // dispatcher separate means main-pane operations stay unchanged.
  function _splitMenuActivated(entry) {
    const payload = String(entry?.payload ?? "")
    const target = root._menuTarget
    if (payload === "splitOpen") { root._splitOpenSelection(); return true }
    if (payload === "splitOpenTargetPath") {
      const row = target?.kind === "splitRows" ? target.row : null
      const parent = root._parentLocation(String(row?.path ?? ""))
      if (parent !== "") {
        root.activePane = "split"
        // The parent can be the search root itself, where no directory change
        // would close the search; the target path always leaves search mode.
        root._closeSplitSearch(false)
        root._loadSplitDir(parent, true, String(row?.path ?? ""))
      }
      return true
    }
    if (payload === "splitOpenNewTab") {
      const path = target?.kind === "splitRows" && target.row?.isDir === true
        ? target.row.path : root.splitDir
      root._newSplitTab(path, true)
      return true
    }
    if (payload === "splitRootBrowse") {
      const path = target?.kind === "splitRows" && target.row?.isDir === true
        ? target.row.path : root.splitDir
      root._browseAsRoot(path, "split")
      return true
    }
    if (payload === "splitOpenTerminal") {
      const selected = root.splitSelectedRows
      const path = selected.length === 1 && selected[0].isDir === true
        ? selected[0].path : root.splitDir
      root._openTerminal(path)
      return true
    }
    if (payload === "splitCopyOther") { root._splitCopyToMain(false); return true }
    if (payload === "splitMoveOther") { root._splitCopyToMain(true); return true }
    if (payload === "splitCut") { root._splitCopySelection(true); return true }
    if (payload === "splitCopy") { root._splitCopySelection(false); return true }
    if (payload === "splitPaste") { root._splitPaste(); return true }
    if (payload === "splitCopyPath") { root._splitCopyPath(); return true }
    if (payload === "splitCopyCurrentPath") {
      Quickshell.clipboardText = root._displayPath(root.splitDir,
        root._splitRootBrowsePath)
      root._showNotice("Copied folder path")
      return true
    }
    if (payload === "splitSetWallpaper") {
      const row = target?.kind === "splitRows" ? target.row : null
      root._setAsWallpaper(row, true)
      return true
    }
    if (payload === "splitSelectAll") { root._selectAllSplit(); return true }
    if (payload === "splitBulkRename") { root._bulkRenameOpen("split"); return true }
    if (payload === "splitDuplicate") { root._splitDuplicate(); return true }
    if (payload === "splitTrash") { root._trashSplitSelection(); return true }
    if (payload === "splitDelete") { root._confirmSplitDelete(); return true }
    if (payload === "splitShred") { root._shredOpen(true); return true }
    if (payload === "splitTemplate") { root._newFromTemplate(entry, true); return true }
    if (payload === "splitMkdir") { root._splitNewFolder(); return true }
    if (payload === "splitNewfile") { root._splitNewFile(); return true }
    if (payload === "splitProperties") { root._splitProperties(); return true }
    if (payload === "splitFolderProperties") {
      root._showPropertiesFor(root.splitDir, root._splitRootBrowsePath, "split")
      return true
    }
    return false
  }

  function _addBookmark(path, insertAt) {
    const clean = FilePickerModel.normalizePath(String(path ?? ""), root.dir)
    if (clean === "") return
    if (root.bookmarksStore.isBookmarked(clean)) {
      root._showNotice("Already in bookmarks")
      return
    }
    bookmarkSettleTimer.stop()
    root._bookmarkNewPath = ""
    let fullIndex = -1
    const displayedAt = Number(insertAt)
    const betweenRows = Number.isFinite(displayedAt) && displayedAt >= 0
    if (Number.isFinite(displayedAt) && displayedAt >= 0) {
      const rows = root.bookmarkedRows
      if (displayedAt < rows.length) {
        const nextPath = FilePickerModel.normalizePath(String(rows[displayedAt]?.path ?? ""))
        for (let i = 0; i < root.bookmarksStore.bookmarks.length; i++) {
          const bookmark = root.bookmarksStore.bookmarks[i]
          if (bookmark.local === true
              && FilePickerModel.normalizePath(String(bookmark.path ?? "")) === nextPath) {
            fullIndex = i
            break
          }
        }
      } else {
        fullIndex = root.bookmarksStore.bookmarks.length
      }
    }
    if (betweenRows) root._bookmarkNewPath = clean
    if (root.bookmarksStore.addBookmark(clean, FilePickerModel.basename(clean), fullIndex)) {
      // The new row grows from zero height once, so the rows below it slide
      // down under the same motion policy as the rest of the window.
      if (betweenRows) bookmarkSettleTimer.restart()
      return
    }
    root._bookmarkNewPath = ""
    root._showNotice("Bookmarks are still loading", true)
  }

  // The pointer's Y over the bookmarks list decides which visible row the
  // dragged folder goes before. The line is drawn at that row boundary, not
  // as a whole-section highlight.
  function _bookmarkDropAt(x, y) {
    if (!root.prefs.sidebarOpen || sidebar.width < 1
        || typeof bookmarksSection === "undefined"
        || typeof bookmarkColumn === "undefined")
      return false
    const at = bookmarksSection.mapToItem(content, 0, 0)
    const inside = x >= at.x && x <= at.x + bookmarksSection.width
      && y >= at.y && y <= at.y + bookmarksSection.height
    if (!inside) {
      root._bookmarkDropIndex = -1
      root._bookmarkDropLineY = -1
      return false
    }
    const rows = root.bookmarkedRows
    const local = bookmarkColumn.mapFromItem(content, x, y)
    let index = rows.length
    for (let i = 0; i < bookmarkColumn.rows.length; i++) {
      const row = bookmarkColumn.rowItem(i)
      if (row === null || row === undefined) continue
      if (local.y < row.y + row.height / 2) {
        index = i
        break
      }
    }
    let lineY = bookmarkHeader.height
    if (rows.length === 0) {
      // No rows yet: the first bookmark lands directly under the heading.
    } else if (index < bookmarkColumn.rows.length) {
      const row = bookmarkColumn.rowItem(index)
      if (row !== null && row !== undefined)
        lineY += row.y - 1
    } else {
      lineY += bookmarkColumn.height - 1
    }
    root._bookmarkDropIndex = index
    root._bookmarkDropLineY = Math.max(bookmarkHeader.height,
      Math.min(bookmarksSection.height - 2, lineY))
    return true
  }

  function _moveBookmark(from, to) {
    const rows = root.bookmarkedRows
    if (!Number.isFinite(from) || !Number.isFinite(to)
        || from < 0 || to < 0 || from >= rows.length || to >= rows.length)
      return
    if (from === to) return
    const fromPath = FilePickerModel.normalizePath(String(rows[from]?.path ?? ""))
    let fullFrom = -1
    let fullTo = -1
    for (let i = 0; i < root.bookmarksStore.bookmarks.length; i++) {
      const bookmark = root.bookmarksStore.bookmarks[i]
      if (bookmark.local !== true) continue
      const path = FilePickerModel.normalizePath(String(bookmark.path ?? ""))
      if (path === fromPath) fullFrom = i
      if (path === FilePickerModel.normalizePath(String(rows[to]?.path ?? ""))) fullTo = i
    }
    if (fullFrom < 0 || fullTo < 0) return
    root.bookmarksStore.moveBookmark(fullFrom, fullTo)
  }

  function _bookmarkPathValue(raw) {
    let text = String(raw ?? "").trim()
    if (text === "" || text === "trash:") return ""
    if (root._isRemoteUri(text)
        || /^[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(text)) return ""
    return FilePickerModel.normalizePath(FilePickerModel.expandHome(text, Paths.home), Paths.home)
  }

  function _bookmarkPathInvalid(raw) {
    const text = String(raw ?? "").trim()
    if (text === "") return false
    const clean = root._bookmarkPathValue(text)
    return clean === "" || clean === "/"
  }

  function _openBookmarkEditor(bookmark) {
    if (!bookmark || bookmark.local !== true) return
    root._beginDialog("bookmark")
    root._closeMenus()
    root._bookmarkEditFrom = String(bookmark.path ?? "")
    root.bookmarkEditPath = root._bookmarkEditFrom
    // A label that merely repeats the folder name is the implicit case: leave
    // the field empty so changing the path moves the name with it.
    const label = String(bookmark.label ?? "")
    root.bookmarkEditLabel = label === FilePickerModel.basename(root._bookmarkEditFrom)
      ? "" : label
    root.bookmarkEditError = ""
    root.bookmarkEditOpen = true
    Qt.callLater(function() {
      if (root.bookmarkEditOpen) bookmarkPathField.grabFocus()
    })
  }

  function _closeBookmarkEditor() {
    root.bookmarkEditOpen = false
    root.bookmarkEditError = ""
  }

  function _submitBookmarkEditor() {
    const clean = root._bookmarkPathValue(root.bookmarkEditPath)
    if (clean === "" || clean === "/") {
      root.bookmarkEditError = "Enter a local folder path"
      return
    }
    if (clean !== root._bookmarkEditFrom && root.bookmarksStore.isBookmarked(clean)) {
      root.bookmarkEditError = "That folder is already bookmarked"
      return
    }
    if (!root.bookmarksStore.updateBookmark(root._bookmarkEditFrom, clean,
        root.bookmarkEditLabel)) {
      root.bookmarkEditError = root.bookmarksStore.bookmarksReady
        ? "That bookmark no longer exists" : "Bookmarks are still loading"
      return
    }
    root._closeBookmarkEditor()
  }

  // Removal mirrors insertion: the row collapses first, then the model drops
  // it, so the rows below slide up instead of jumping.
  function _removeBookmarkAnimated(path) {
    const clean = FilePickerModel.normalizePath(String(path ?? ""))
    if (clean === "") return
    bookmarkRemoveTimer.stop()
    if (!MotionPolicy.enabled) {
      root._bookmarkRemovePath = ""
      root.bookmarksStore.removeBookmark(clean)
      return
    }
    root._bookmarkRemovePath = clean
    bookmarkRemoveTimer.restart()
  }

  // Ends the drag interaction. The card's last identity and destination stay
  // published so its fade-out keeps showing the drag that just ended; every
  // consumer outside the card gates on `_dragActive`, and the next activation
  // overwrites them before the card maps again.
  function _dragReset() {
    root._dragCandidatePaths = []
    root._dragSourcePane = ""
    root._clearDragTab()
    root._dragActive = false
    root._bookmarkDragHot = false
    root._bookmarkDropIndex = -1
    root._bookmarkDropLineY = -1
  }

  function _dragPathsForPane(pane, index) {
    const row = root._hitRow(index, pane === "split")
    if (!row) return []
    const path = String(row.path ?? "")
    const selected = pane === "split"
      ? root.splitSelectedPaths : root.selectedPaths
    if (selected.indexOf(path) >= 0) return selected.slice()
    return path !== "" ? [path] : []
  }

  function _dragCanStart(pane) {
    return pane === "split" ? root.splitOpen && root.splitDir !== ""
        && !root.splitRootBrowseActive
      : !root.trashOpen && !root.rootBrowseActive && root.dir !== ""
  }

  // The text/uri-list payload for a native drag: local paths encoded
  // per segment (spaces, #, non-ASCII survive), network URIs as written
  // (GVfs already percent-encoded them). CRLF per RFC 2483.
  function _externalFileUris(paths) {
    if (paths.length === 0) return ""
    const uris = []
    for (const path of paths) {
      const text = String(path ?? "")
      if (text.startsWith("/")) uris.push(FileUri.toUri(text))
      else if (root._isRemoteUri(text)) uris.push(text)
      else return ""
    }
    return uris.join("\r\n") + "\r\n"
  }

  property bool _externalDragActive: false

  function _updateFileDrag(source, mouse) {
    // No publishing from the originating grab while the native drag
    // runs: outside this window its reported position is clamped to
    // the window, which teleported the card away from the pointer.
    // DropAreas own FM territory; the compositor cursor feed owns
    // everything else (one publisher at a time, see FileDragPreview).
    if (root._externalDragActive && source.pressed) return true
    if (root._dragCandidatePaths.length === 0 || !source.pressed) return false
    if (!root._dragActive) {
      const dx = mouse.x - root._dragPressX
      const dy = mouse.y - root._dragPressY
      if (dx * dx + dy * dy <= 49) return false
      root._dragActive = true
      root._dragPaths = root._dragCandidatePaths.slice()
      root._dragPath = root._dragPaths.length === 1 ? root._dragPaths[0] : ""
      root._dragName = root._dragPath !== "" ? FilePickerModel.basename(root._dragPath)
        : root._dragPaths.length + " items"
      const row = root._rowForPathIn(root._dragPath, root._dragSourcePane === "split")
      root._dragIcon = row ? root._iconOf(row) : "selection"
      root._dragIsDir = row?.isDir === true
    }
    const at = source.mapToItem(content, mouse.x, mouse.y)
    if (!content.contains(at)) {
      const payload = root._externalFileUris(root._dragPaths)
      if (payload !== "") {
        // Hand the existing pointer gesture to the platform once it leaves
        // the window. Pane and bookmark targets use the local gesture.
        // The in-window preview cannot paint out here, so the shared
        // preview card takes over from the boundary point; the native
        // drag's own lifecycle ends it on drop or cancel.
        const globalAt = content.mapToGlobal(at.x, at.y)
        FileDragPreview.begin(root._windowKey, root._dragName, root._dragIcon,
          root._dragIsDir, root._dragPaths.length, globalAt.x, globalAt.y)
        root._externalDragActive = true
        root._dragReset()
        externalFileDrag.Drag.mimeData = { "text/uri-list": payload }
        externalFileDrag.Drag.active = true
        return true
      }
    }
    root._dragContentX = at.x
    root._dragContentY = at.y
    root._updateDragDropTarget(at.x, at.y)
    root._dragCopyMode = (mouse.modifiers & Qt.ControlModifier) !== 0
    root._bookmarkDragHot = root._dragDropPane === "" && root._dragPath !== ""
      && root._bookmarkDropAt(at.x, at.y)
    return true
  }

  function _contentRect(item) {
    const point = item.mapToItem(content, 0, 0)
    return { x: point.x, y: point.y, width: item.width, height: item.height }
  }

  function _pointInRect(rect, x, y) {
    return x >= rect.x && y >= rect.y
      && x <= rect.x + rect.width && y <= rect.y + rect.height
  }

  function _dragDropPaneAt(x, y) {
    if (!root.splitOpen || root.splitVisibleWidth < 1) return ""
    const mainRect = root._contentRect(listingArea)
    const splitRect = root._contentRect(splitPane)
    // A tab is its own target; the file-view highlight starts underneath it.
    const splitTop = splitRect.y + splitTabStrip.height + splitRootStrip.height
    if (root._dragSourcePane === "main"
        && x >= splitRect.x && x <= splitRect.x + splitRect.width
        && y >= splitTop && y <= splitRect.y + splitRect.height) return "split"
    if (root._dragSourcePane === "split"
        && root._pointInRect(mainRect, x, y)) return "main"
    return ""
  }

  function _dragTabAt(x, y) {
    if (!root.splitOpen) return null
    const mainHit = tabStrip.tabAtContentPoint(x, y)
    const splitHit = splitTabStrip.tabAtContentPoint(x, y)
    const hit = mainHit !== null ? mainHit : splitHit
    if (hit === null || hit.trash === true) return null
    if (hit.pane === root._dragSourcePane) return null
    return hit
  }

  function _clearDragTab() {
    dragTabTimer.stop()
    root._dragTabPane = ""
    root._dragTabId = ""
    root._dragTabDir = ""
  }

  function _updateDragTab(x, y) {
    const hit = root._dragTabAt(x, y)
    if (hit === null) {
      root._clearDragTab()
      return false
    }
    const changed = hit.id !== root._dragTabId
    root._dragTabPane = hit.pane
    root._dragTabId = hit.id
    root._dragTabDir = hit.dir
    if (hit.current) dragTabTimer.stop()
    else if (changed || !dragTabTimer.running) dragTabTimer.restart()
    return true
  }

  function _openDragTab() {
    if (!root._dragActive || root._dragTabId === "") return
    if (root._dragTabPane === "split") root._activateSplitTab(root._dragTabId)
    else root._activateTab(root._dragTabId)
  }

  // Whether a path can be the destination of the current drag. It must not be
  // one of the dragged folders or inside one, and at least one dragged entry
  // must actually leave its current folder; a folder already holding every
  // entry is not a move.
  function _dragDropFolderValid(path) {
    const target = String(path ?? "")
    if (target === "") return false
    let moves = 0
    for (let i = 0; i < root._dragPaths.length; i++) {
      const source = root._dragPaths[i]
      if (root._pathNestsIn(source, target)) return false
      if (FilePickerModel.parentPath(source) !== target) moves++
    }
    return moves > 0
  }

  // The directory row under the pointer, as a drop destination. A folder the
  // entry already sits in, and a folder that holds any dragged entry, are not
  // destinations: the first is not a move and the second would move a folder
  // into itself or one of its descendants.
  function _dragFolderAt(x, y) {
    const panes = ["main", "split"]
    for (let i = 0; i < panes.length; i++) {
      const pane = panes[i]
      if (pane === "split" && (!root.splitOpen || root.splitVisibleWidth < 1))
        continue
      const local = pane === "split"
        ? splitRubberBand.mapFromItem(content, x, y)
        : rubberBand.mapFromItem(content, x, y)
      const index = pane === "split"
        ? root._splitRowIndexAt(local.x, local.y)
        : root._rowIndexAt(local.x, local.y)
      if (index === null || index < 0) continue
      const row = root._hitRow(index, pane === "split")
      if (row?.isDir !== true) continue
      // A folder that refuses creation is not a drop destination; the
      // row's own write fact is exactly the create-inside capability.
      if (row.writable === false) continue
      const path = String(row.path ?? "")
      if (!root._dragDropFolderValid(path)) return null
      return { path: path, pane: pane }
    }
    return null
  }

  function _updateDragDropTarget(x, y) {
    if (root._updateDragTab(x, y)) {
      root._dragDropPane = root._dragTabPane
      root._dragDropFolder = ""
      root._dragDropFolderPane = ""
      return
    }
    const folder = root._dragFolderAt(x, y)
    root._dragDropFolder = folder === null ? "" : folder.path
    root._dragDropFolderPane = folder === null ? "" : folder.pane
    root._dragDropPane = root._dragDropPaneAt(x, y)
  }

  function _pathNestsIn(path, folder) {
    const clean = FilePickerModel.normalizePath(String(path ?? ""))
    const target = FilePickerModel.normalizePath(String(folder ?? ""))
    if (clean === "" || target === "") return false
    return target === clean || target.startsWith(clean + "/")
  }

  // Resolve the dragged entries onto a destination folder. A row under the
  // pointer wins over the containing pane's directory, so a same-pane drop
  // and a cross-pane drop land where the pointer points. Conflict checking,
  // the transfer and the error notices are Paste's own path.
  function _dropOnOtherPane(modifiers) {
    if (root._dragPaths.length === 0) return false
    const folder = root._dragDropFolder
    const pane = folder !== "" ? root._dragDropFolderPane : root._dragDropPane
    if (pane === "") return false
    if (pane === "main" && (root.trashOpen || root.rootBrowseActive)) {
      root._showNotice("Open a normal folder in the left pane first", true)
      return true
    }
    if (folder === "" && pane === "split" && root._dragTabDir === ""
        && !root.splitDirWritable) {
      root._showNotice(root.splitCreateBlockReason, true)
      return true
    }
    if (folder === "" && pane === "main" && root._dragTabDir === ""
        && !root.canCreateHere) {
      root._showNotice(root.createBlockReason, true)
      return true
    }
    if (root.operationBusy) {
      root._showNotice("Wait for the current operation to finish")
      return true
    }
    const destination = folder !== "" ? folder
      : (root._dragTabDir !== "" ? root._dragTabDir
        : (pane === "split" ? root.splitDir : root.dir))
    if (destination === "" || destination === "trash:") return false
    for (let i = 0; i < root._dragPaths.length; i++) {
      if (root._pathNestsIn(root._dragPaths[i], destination)) {
        root._showNotice("A folder cannot be moved into itself", true)
        return true
      }
    }
    // An entry already in the destination has nothing to do; the rest of the
    // selection still moves. Without this a drop on the entry's own folder
    // would ask the backend to move a path onto itself.
    const sources = root._dragPaths.filter(path =>
      FilePickerModel.parentPath(path) !== destination)
    if (sources.length === 0) return true
    // Dragging between panes moves by default, the conventional two-pane
    // workflow. Holding Ctrl copies instead; the pointer label follows the
    // modifier before the drop.
    root._transferDropped(sources, destination, modifiers)
    return true
  }

  // The one conflict-checked transfer every drop lands through (pane
  // drops and native drops alike). Conflict checking is the same pass
  // Paste uses, so an existing name opens the rename/overwrite prompt
  // instead of being silently replaced or skipped.
  function _transferDropped(sources, destination, modifiers, cutOverride) {
    const cut = cutOverride !== undefined
      ? cutOverride === true : (modifiers & Qt.ControlModifier) === 0
    root._request("conflicts", {
      sources: sources,
      destination: destination
    }, result => {
      const conflicts = Array.isArray(result.conflicts) ? result.conflicts : []
      if (conflicts.length === 0) {
        root._runTransfer(sources, destination, cut)
        return
      }
      root._showPasteConflict(sources, destination, cut, conflicts)
    }, error => {
      root._showNotice(error.message ?? "Could not check the destination", true)
    })
  }

  // A native drop (another application, or a sibling File Manager
  // window's external drag) resolves its destination under the pointer:
  // a writable folder row wins, otherwise the pane directory, judged by
  // the same creation capability as every other write. External drops
  // copy, never move: the source application keeps its files.
  function _dropExternalUrls(urls, x, y, modifiers) {
    const paths = []
    for (const url of (urls ?? [])) {
      const text = String(url ?? "")
      if (FileUri.isFileUri(text)) {
        const local = FileUri.fromUri(text)
        if (local !== "") paths.push(local)
      } else if (root._isRemoteUri(text)) {
        paths.push(text)
      }
    }
    if (paths.length === 0) return false
    if (root.trashOpen || root.dir === "") return false
    if (root.operationBusy) {
      root._showNotice("Wait for the current operation to finish")
      return true
    }
    let destination = ""
    let pane = "main"
    const panes = ["main", "split"]
    for (const candidate of panes) {
      if (candidate === "split" && (!root.splitOpen || root.splitVisibleWidth < 1))
        continue
      const local = candidate === "split"
        ? splitRubberBand.mapFromItem(content, x, y)
        : rubberBand.mapFromItem(content, x, y)
      const index = candidate === "split"
        ? root._splitRowIndexAt(local.x, local.y) : root._rowIndexAt(local.x, local.y)
      if (index === null || index < 0) continue
      const row = root._hitRow(index, candidate === "split")
      if (row?.isDir !== true || row.writable === false) continue
      const folder = String(row.path ?? "")
      let valid = folder !== ""
      let moves = false
      for (const source of paths) {
        if (root._pathNestsIn(source, folder)) { valid = false; break }
        if (root._parentLocation(source) !== folder) moves = true
      }
      if (valid && moves) {
        destination = folder
        pane = candidate
        break
      }
    }
    if (destination === "") {
      const splitRect = root.splitOpen ? root._contentRect(splitPane) : null
      const inSplit = splitRect !== null && x >= splitRect.x
        && x <= splitRect.x + splitRect.width && y >= splitRect.y
        && y <= splitRect.y + splitRect.height
      pane = inSplit ? "split" : "main"
      destination = pane === "split" ? root.splitDir : root.dir
    }
    if (pane === "main" && root.rootBrowseActive) return false
    if (pane === "main" && destination === root.dir && !root.canCreateHere) {
      root._showNotice(root.createBlockReason, true)
      return true
    }
    if (pane === "split" && destination === root.splitDir && !root.splitDirWritable) {
      root._showNotice(root.splitCreateBlockReason, true)
      return true
    }
    if (destination === "" || destination === "trash:") return false
    for (const source of paths) {
      if (root._pathNestsIn(source, destination)) {
        root._showNotice("A folder cannot be moved into itself", true)
        return true
      }
    }
    const sources = paths.filter(path => root._parentLocation(path) !== destination)
    if (sources.length === 0) return true
    root._transferDropped(sources, destination, modifiers, false)
    return true
  }

  function _openBookmarkMenu(bookmark, point) {
    root._menuTarget = { kind: "bookmark", bookmark: bookmark }
    root._menuEntries = [
      { label: "Open", icon: "file-folder", payload: "openBookmark" },
      { label: "Open in New Tab", icon: "file-folder", payload: "openBookmarkNewTab" },
      { separator: true },
      { label: "Edit bookmark", icon: "pencil", payload: "editBookmark" },
      { separator: true },
      { label: "Remove from bookmarks", icon: "star-filled", payload: "removeBookmark" }
    ]
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  // The path bar copies what the pointer is over: the whole current path on
  // empty space, or the path up to the crumb under the pointer.
  function _openPathCopyMenu(path, point) {
    root._menuTarget = { kind: "pathCopy", path: String(path ?? "") }
    root._menuEntries = [
      { label: "Copy absolute path", icon: "text-input", payload: "copyAbsolutePath" }
    ]
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  // Places are fixed sidebar entries with no editable metadata, so their menu
  // is only the two ways to open one.
  function _openPlaceMenu(place, point) {
    root._menuTarget = { kind: "place", place: place }
    root._menuEntries = [
      { label: "Open", icon: "file-folder", payload: "openPlace" },
      { label: "Open in New Tab", icon: "file-folder", payload: "openPlaceNewTab" }
    ]
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  // The Trash row is reachable without opening the Trash view, so its menu
  // offers the one action that needs no listing.
  function _openTrashMenu(point) {
    root._menuTarget = { kind: "trash" }
    root._menuEntries = [
      { label: "Empty Trash", icon: "trash", iconColor: "red",
        payload: "emptyTrash", enabled: root.trashHasItems }
    ]
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  function _menuActivated(entry) {
    const target = root._menuTarget
    if (!entry || target === null) return
    const payload = String(entry.payload ?? "")
    if (payload === "openWith" || payload === "openWithPending"
        || payload === "openIn") return
    if (payload === "openWithApp") {
      const rows = target.kind === "rows" || target.kind === "splitRows"
        ? target.rows : []
      const pane = target?.pane === "split" ? "split" : "main"
      root._launchOpenWith(root._openWithTargets(rows, pane), String(entry.appId ?? ""),
        String(entry.label ?? ""))
      return
    }
    if (payload === "openWithPicker") {
      const rows = target.kind === "rows" || target.kind === "splitRows"
        ? target.rows : []
      root._openOpenWithPicker(rows, target?.pane === "split" ? "split" : "main")
      return
    }
    if (payload === "print" || payload === "printAs") {
      const rows = target.kind === "rows" || target.kind === "splitRows"
        ? target.rows : []
      const pane = target.kind === "splitRows" ? "split" : "main"
      if (payload === "print") root._printRows(rows, pane)
      else root._openPrintDialog(rows, pane)
      return
    }
    if (payload === "setWallpaper") {
      const row = target.kind === "rows" ? target.row : null
      root._setAsWallpaper(row, false)
      return
    }
    if (payload === "openTargetPath") {
      const row = target.kind === "rows" ? target.row : null
      const parent = root._parentLocation(String(row?.path ?? ""))
      if (parent !== "") root._navigate(parent, true, String(row?.path ?? ""))
      return
    }
    if (payload === "gitStage" || payload === "gitUnstage"
        || payload === "gitDiscard" || payload === "gitRestore"
        || payload === "gitStageAll" || payload === "gitUnstageAll"
        || payload === "gitDiscardAll" || payload === "gitRestoreAll"
        || payload === "gitRefresh") {
      root._activateGitAction(payload, target)
      return
    }
    if (payload === "archiveCompress" || payload === "archiveExtractHere"
        || payload === "archiveExtractTo" || payload === "archiveExtractTrash") {
      root._activateArchiveEntry(payload, target)
      return
    }
    if (payload === "template") {
      root._newFromTemplate(entry, false)
      return
    }
    if (target.pane === "split" && root._splitMenuActivated(entry)) return
    if (payload.startsWith("column:")) {
      root._toggleColumn(payload.substring(7))
      return
    }
    if (payload.startsWith("sort:") || payload.startsWith("group:")
      || payload.startsWith("direction:") || payload === "hiddenLast"
      || payload === "foldersFirst" || payload === "tree"
      || payload === "direction") {
      root._sortMenuActivated(entry)
      return
    }
    if (payload === "openSplit") {
      const path = target.kind === "rows" && target.row?.isDir === true
        ? target.row.path : root.dir
      root._openInSplit(path)
      return
    }
    if (payload === "openBookmark") {
      root._openLocation(target.bookmark.path, true)
      return
    }
    if (payload === "openBookmarkNewTab") {
      root._openInNewTab(target.bookmark.path, false)
      return
    }
    if (payload === "openPlace") {
      root._openLocation(target.place.path, true)
      return
    }
    if (payload === "openPlaceNewTab") {
      root._openInNewTab(target.place.path, false)
      return
    }
    if (payload === "addBookmark") {
      root._addBookmark(String(target.row?.path ?? ""))
      return
    }
    if (payload === "removeBookmarkPath") {
      root._removeBookmarkAnimated(String(target.row?.path ?? ""))
      return
    }
    if (payload === "openNewTab") {
      if (target.kind === "empty") root._openInNewTab(root.trashOpen ? "trash:" : root.dir, true)
      else if (target.kind === "rows" && target.row?.isDir === true) {
        if (root._denyRestrictedFolder(target.row)) return
        root._openInNewTab(target.row.path, true)
      }
      return
    }
    if (payload === "networkOpen") {
      root._activateNetwork(target.network)
      return
    }
    if (payload === "networkPin") {
      root._pinNetwork(target.network)
      return
    }
    if (payload === "networkUnpin") {
      root._unpinNetwork(target.network)
      return
    }
    if (payload === "networkEdit") {
      root._openNetworkDialog("edit", target.network)
      return
    }
    if (payload === "networkDisconnect") {
      root._disconnectNetwork(target.network)
      return
    }
    if (payload === "networkProperties") {
      root._showNetworkProperties(target.network)
      return
    }
    if (payload === "networkCopyAddress") {
      Quickshell.clipboardText = String(target.network?.uri ?? "")
      return
    }
    if (payload === "deviceOpen") {
      root._activateDevice(target.device)
      return
    }
    if (payload === "deviceRootBrowse") {
      root._browseAsRoot(String(target.device?.path ?? ""))
      return
    }
    if (payload === "deviceMount") {
      root._mountDevice(target.device)
      return
    }
    if (payload === "deviceUnlock") {
      root._promptUnlock(target.device)
      return
    }
    if (payload === "deviceUnmount") {
      root._unmountDevice(target.device)
      return
    }
    if (payload === "deviceSetMountPoint") {
      root._openMountPoint(target.device)
      return
    }
    if (payload === "refreshDevices" || payload === "refreshDrives") {
      root._loadPlaces()
      root._loadNetworks()
      return
    }
    if (payload === "showHiddenDevices") {
      root._toggleHiddenDrives()
      return
    }
    if (payload === "deviceProperties") {
      root._showDeviceProperties(target.device)
      return
    }
    if (payload === "deviceHide") {
      // Removable media has no permanent slot; the menu hides the entry, and
      // this guard keeps an older menu from hiding it anyway.
      if (target.device?.removable !== true)
        root._setDeviceHidden(target.device, true)
      return
    }
    if (payload === "deviceUnhide") {
      root._setDeviceHidden(target.device, false)
      return
    }
    if (payload === "editBookmark") {
      root._openBookmarkEditor(target.bookmark)
      return
    }
    if (payload === "removeBookmark") {
      root._removeBookmarkAnimated(target.bookmark.path)
      return
    }
    if (payload === "selectAll") {
      root._selectAll()
      return
    }
    if (payload === "refresh") {
      root._reload()
      return
    }
    if (payload === "folderProperties") {
      root._showPropertiesFor(root.dir)
      return
    }
    if (payload === "trash") {
      root._trashSelection()
      return
    }
    if (payload === "restore") {
      root._restoreSelection()
      return
    }
    if (payload === "openOriginal") {
      root._openOriginalLocation()
      return
    }
    if (payload === "restoreAll") {
      root._restoreAllTrash()
      return
    }
    if (payload === "emptyTrash") {
      root._confirmEmptyTrash()
      return
    }
    if (payload === "rootBrowse") {
      const selected = target.kind === "empty" ? [] : root._selectedRows
      const path = selected.length === 1 && selected[0].isDir === true
        ? selected[0].path : root.dir
      root._browseAsRoot(path)
      return
    }
    if (payload === "terminal") {
      // A mounted sidebar entry's synthetic row is the target; a listed
      // row's terminal follows the selection the menu was opened on.
      if (target.kind === "rows" && target.row?.isDir === true
          && (target.network !== undefined || target.device !== undefined)) {
        root._openTerminal(String(target.row.path ?? ""))
        return
      }
      const selected = target.kind === "empty" ? [] : root._selectedRows
      const path = selected.length === 1 && selected[0].isDir === true
        ? selected[0].path : selected.length === 1
          ? FilePickerModel.parentPath(selected[0].path) : root.dir
      root._openTerminal(path)
      return
    }
    if (payload === "copyPath") {
      root._copyPath()
      return
    }
    if (payload === "copyCurrentPath") {
      Quickshell.clipboardText = root._displayPath(root.dir)
      root._showNotice("Copied folder path")
      return
    }
    if (payload === "copyAbsolutePath") {
      Quickshell.clipboardText = root._absolutePathForClipboard(target.path)
      root._showNotice("Copied absolute path")
      return
    }
    if (payload === "delete") {
      root._confirmDelete()
      return
    }
    if (payload === "shred") {
      root._shredOpen(false)
      return
    }
    if (payload === "copyToRight" || payload === "moveToRight") {
      root._mainCopyToSplit(payload === "moveToRight")
      return
    }
    if (payload === "cut") {
      root._copySelection(true)
      return
    }
    if (payload === "copy") {
      root._copySelection(false)
      return
    }
    if (payload === "paste") {
      root._paste()
      return
    }
    if (payload === "rename") {
      root._renameSelection()
      return
    }
    if (payload === "bulkRename") {
      root._bulkRenameOpen("main")
      return
    }
    if (payload === "duplicate") {
      root._runTransfer(root._selectionIdentities(false), root.dir, false, true)
      return
    }
    if (payload === "mkdir") {
      root._newFolder()
      return
    }
    if (payload === "newfile") {
      root._newFile()
      return
    }
    if (payload === "properties") {
      root._showProperties()
      return
    }
    if (payload === "open") {
      root._openSelected()
    }
  }

  function _showDeviceProperties(device) {
    if (!device) return
    const generation = ++root._propertiesGen
    root._request("deviceInfo", {
      device: String(device.device ?? ""),
      path: String(device.path ?? device.mountPath ?? "")
    }, result => {
      if (generation !== root._propertiesGen || root.promptOpen) return
      const lines = Array.isArray(result.lines) ? result.lines : []
      const diskName = String(result.title ?? root._deviceLabel(device)).trim()
        || String(device.device ?? "")
      root.prompt = {
        kind: "deviceProperties",
        title: diskName + " Properties",
        message: diskName,
        input: false,
        lines: lines,
        accept: "Close"
      }
      root.promptOpen = true
      root._startDeviceHealth(device, result.health)
    }, error => {
      if (generation === root._propertiesGen)
        root._showNotice(error.message ?? "Could not read the disk information", true)
    })
  }

  function _devicePropertiesTitleHtml() {
    const name = String(root.displayPrompt.message ?? "").trim()
    const accent = String(Ui.solid("accent"))
    return '<font color="' + accent + '">' + Listing.escapeHtml(name)
      + '</font> Properties'
  }

  function _terminalDeviceHealthResult(state, reason, canRefresh) {
    return {
      state: String(state ?? "unavailable"),
      status: String(state ?? "unavailable"),
      statusText: state === "loading" ? "Checking SMART"
        : state === "sleeping" ? "Sleeping"
        : state === "unsupported" ? "Unsupported"
        : state === "permission-denied" ? "Permission denied"
        : state === "unavailable" ? "Unavailable" : "Unknown",
      message: String(reason ?? ""),
      reason: String(reason ?? ""),
      sampleUpdated: null,
      temperature: null,
      powerOnHours: null,
      badSectors: null,
      failingAttributes: null,
      failingAttributesInPast: null,
      wearUsed: null,
      availableSpare: null,
      availableSpareThreshold: null,
      mediaErrors: null,
      criticalWarnings: null,
      criticalWarningText: null,
      metrics: [],
      capabilities: { refresh: canRefresh === true, nvmeSampling: false }
    }
  }

  function _startDeviceHealth(device, target) {
    root._deviceHealthGen += 1
    root._deviceHealthRefreshing = false
    root._deviceHealthDetailError = ""
    root._deviceHealthDetailsPending = false
    root._deviceHealthOverviewPending = false
    root._deviceHealthAttributes = []
    root._deviceHealthDetailsLoaded = false
    root._deviceHealth = root._terminalDeviceHealthResult("loading", "Reading SMART health…", false)
    root._deviceHealthRevision += 1
    const health = target && typeof target === "object" ? target : ({})
    root._deviceHealthDevice = String(device.device ?? "")
    root._deviceHealthDrive = String(health.drive ?? "")
    root._deviceHealthFamily = String(health.family ?? "")
    root._deviceHealthDriveKey = root._deviceHealthDrive !== ""
      ? root._deviceHealthDrive : (root._deviceHealthDevice !== "" ? "device:" + root._deviceHealthDevice : "")
    const initial = String(health.state ?? "ready")
    if (root._deviceHealthDrive === "" || root._deviceHealthFamily === "") {
      const state = initial === "ready" ? "unavailable" : initial
      const reason = String(health.reason ?? "")
        || (state === "unsupported" ? "SMART is not supported for this drive."
          : "SMART health is unavailable for this drive.")
      root._deviceHealth = root._terminalDeviceHealthResult(state, reason, false)
      root._deviceHealthRevision += 1
      return
    }
    root._deviceHealthBusy = root._healthIsBusy(root._deviceHealthDriveKey)
    root._loadDeviceHealthOverview()
  }

  function _loadDeviceHealthOverview() {
    const started = root._sendDeviceHealthRequest("deviceHealth", result => {
      root._applyDeviceHealthResult(result, false, false)
    }, error => root._applyDeviceHealthError(error, false))
    if (!started && root._healthIsBusy(root._deviceHealthDriveKey))
      root._deviceHealthOverviewPending = true
  }

  function _stopDeviceHealth() {
    root._deviceHealthGen += 1
    root._deviceHealthRefreshing = false
    root._deviceHealthBusy = false
    root._deviceHealthDetailsPending = false
    root._deviceHealthOverviewPending = false
    root._deviceHealthDetailError = ""
    root._deviceHealth = ({})
    root._deviceHealthAttributes = []
    root._deviceHealthDetailsLoaded = false
    root._deviceHealthDevice = ""
    root._deviceHealthDrive = ""
    root._deviceHealthFamily = ""
    root._deviceHealthDriveKey = ""
    root._deviceHealthRevision += 1
  }

  function _healthIsBusy(key) {
    const id = String(key ?? "")
    return id !== "" && root._healthInFlight[id] !== undefined
  }

  function _healthBegin(key) {
    const id = String(key ?? "")
    if (id === "" || root._healthInFlight[id] !== undefined) return 0
    const token = ++root._deviceHealthTokenSeq
    const next = Object.assign({}, root._healthInFlight)
    next[id] = token
    root._healthInFlight = next
    if (id === root._deviceHealthDriveKey) root._deviceHealthBusy = true
    return token
  }

  function _healthEnd(key, token) {
    const id = String(key ?? "")
    if (id === "" || root._healthInFlight[id] !== token) return false
    const next = Object.assign({}, root._healthInFlight)
    delete next[id]
    root._healthInFlight = next
    if (id === root._deviceHealthDriveKey) {
      root._deviceHealthBusy = false
      if (root._deviceHealthDetailsPending || root._deviceHealthOverviewPending)
        Qt.callLater(root._deviceHealthFlushPending)
    }
    return true
  }

  function _sendDeviceHealthRequest(command, onOk, onFail) {
    if (!root.promptOpen || root.prompt.kind !== "deviceProperties") return false
    const key = root._deviceHealthDriveKey
    if (key === "") return false
    const token = root._healthBegin(key)
    if (token === 0) return false
    const generation = root._deviceHealthGen
    const args = {
      device: root._deviceHealthDevice,
      drive: root._deviceHealthDrive,
      family: root._deviceHealthFamily
    }
    const id = root._request(command, args, result => {
      root._healthEnd(key, token)
      if (generation !== root._deviceHealthGen || !root.promptOpen
          || root.prompt.kind !== "deviceProperties" || key !== root._deviceHealthDriveKey) return
      onOk(result ?? {})
    }, error => {
      root._healthEnd(key, token)
      if (generation !== root._deviceHealthGen || !root.promptOpen
          || root.prompt.kind !== "deviceProperties" || key !== root._deviceHealthDriveKey) return
      onFail(error ?? {})
    })
    if (id === 0) {
      root._healthEnd(key, token)
      return false
    }
    return true
  }

  function _deviceHealthFlushPending() {
    if (!root.promptOpen || root.prompt.kind !== "deviceProperties") return
    if (root._healthIsBusy(root._deviceHealthDriveKey)) return
    if (root._deviceHealthOverviewPending) {
      root._deviceHealthOverviewPending = false
      root._loadDeviceHealthOverview()
      return
    }
    if (!root._deviceHealthDetailsPending) return
    root._deviceHealthDetailsPending = false
    root._loadDeviceHealthDetails(false)
  }

  function _refreshDeviceHealth() {
    if (!root._deviceHealthCanRefresh()) return
    root._deviceHealthRefreshing = true
    root._deviceHealthDetailError = ""
    const started = root._sendDeviceHealthRequest("deviceHealthRefresh", result => {
      root._deviceHealthRefreshing = false
      root._applyDeviceHealthResult(result, false, true)
    }, error => {
      root._deviceHealthRefreshing = false
      root._applyDeviceHealthError(error, false)
    })
    if (!started) root._deviceHealthRefreshing = false
  }

  function _loadDeviceHealthDetails(force) {
    if (!root.promptOpen || root.prompt.kind !== "deviceProperties") return
    if (root._deviceHealthDriveKey === "") return
    const state = String(root._deviceHealth.state ?? "")
    if (state !== "ok" && state !== "loading") return
    if (!force && root._deviceHealthDetailsLoaded) return
    if (root._healthIsBusy(root._deviceHealthDriveKey)) {
      root._deviceHealthDetailsPending = true
      return
    }
    root._deviceHealthDetailsPending = false
    const started = root._sendDeviceHealthRequest("deviceHealthAttributes", result => {
      root._applyDeviceHealthResult(result, true, false)
    }, error => {
      root._deviceHealthDetailError = String(error.message ?? "Could not read SMART attributes.")
      root._deviceHealthDetailsLoaded = false
      root._deviceHealthAttributes = []
      root._deviceHealthRevision += 1
    })
    if (!started && root._healthIsBusy(root._deviceHealthDriveKey))
      root._deviceHealthDetailsPending = true
  }

  function _applyDeviceHealthError(error, isDetails) {
    if (isDetails) {
      root._deviceHealthDetailError = String(error.message ?? "Could not read SMART attributes.")
      root._deviceHealthDetailsLoaded = false
      root._deviceHealthAttributes = []
      root._deviceHealthRevision += 1
      return
    }
    const reason = String(error.message ?? "Could not read SMART health.")
    root._deviceHealth = root._terminalDeviceHealthResult("unavailable", reason, false)
    root._deviceHealthRevision += 1
  }

  function _applyDeviceHealthResult(result, isDetails, fromRefresh) {
    if (!root.promptOpen || root.prompt.kind !== "deviceProperties") return
    if (!result || typeof result !== "object") return
    const state = String(result.state ?? "unavailable")
    const previous = root._deviceHealth ?? ({})
    const previousState = String(previous.state ?? "")
    if ((state === "sleeping" || state === "permission-denied")
        && (previousState === "ok" || previousState === "sleeping"
          || previousState === "permission-denied")) {
      // Keep the overview facts the cached properties already reported.
      const merged = Object.assign({}, result)
      const fields = ["temperature", "powerOnHours", "badSectors", "failingAttributes",
        "failingAttributesInPast", "wearUsed", "availableSpare",
        "availableSpareThreshold", "mediaErrors", "criticalWarnings",
        "criticalWarningText"]
      for (const field of fields) {
        if ((merged[field] === null || merged[field] === undefined)
            && previous[field] !== null && previous[field] !== undefined)
          merged[field] = previous[field]
      }
      if ((!Array.isArray(merged.metrics) || merged.metrics.length === 0)
          && Array.isArray(previous.metrics))
        merged.metrics = previous.metrics
      result = merged
    }
    root._deviceHealth = result
    root._deviceHealthRevision += 1
    root._deviceHealthDetailError = ""
    if (isDetails) {
      if (state === "ok") {
        root._deviceHealthAttributes = Array.isArray(result.attributes)
          ? result.attributes.slice() : []
        root._deviceHealthDetailsLoaded = true
      } else {
        root._deviceHealthAttributes = []
        root._deviceHealthDetailsLoaded = false
      }
      return
    }
    root._deviceHealthAttributes = []
    root._deviceHealthDetailsLoaded = false
    if (state === "ok")
      root._loadDeviceHealthDetails(fromRefresh === true)
  }

  function _deviceHealthMetricsSource() {
    const metrics = root._deviceHealth.metrics
    return Array.isArray(metrics) ? metrics : []
  }

  function _deviceHealthMetricText(metric) {
    if (!metric || metric.value === null || metric.value === undefined) return "Not reported"
    return String(metric.value)
  }

  function _deviceHealthStatusColor() {
    const state = String(root._deviceHealth.state ?? "")
    const status = String(root._deviceHealth.status ?? "")
    const label = String(root._deviceHealth.statusText ?? "").toLowerCase()
    if (status === "failing" || status === "critical" || label === "failing"
        || label === "critical" || state === "permission-denied")
      return Ui.solid("red")
    if (status === "warning" || label === "warning") return Ui.solid("orange")
    if (status === "healthy") return Ui.solid("accent")
    return Ui.solid("foreground_0")
  }

  function _deviceHealthAttributeText(attribute) {
    if (!attribute || attribute.value === null || attribute.value === undefined) return "Not reported"
    const unit = String(attribute.unit ?? "")
    return String(attribute.value) + (unit !== "" ? " " + unit : "")
  }

  function _deviceHealthAttributePrimary(attribute) {
    if (!attribute) return "Not reported"
    if (attribute.prettyText !== undefined && attribute.prettyText !== null
        && String(attribute.prettyText) !== "") return String(attribute.prettyText)
    return root._deviceHealthAttributeText(attribute)
  }

  function _deviceHealthAttributeTitle(attribute) {
    if (!attribute) return ""
    return String(attribute.name ?? attribute.id ?? "")
  }

  function _deviceHealthCanRefresh() {
    const caps = root._deviceHealth.capabilities
    return root._deviceHealthDriveKey !== ""
      && caps !== null && caps !== undefined && caps.refresh === true
      && !root._deviceHealthBusy && !root._deviceHealthRefreshing
  }

  function _deviceHealthStatusMessage() {
    const message = String(root._deviceHealth.message ?? "").trim()
    if (message !== "") return message
    const reason = String(root._deviceHealth.reason ?? "").trim()
    if (reason !== "") return reason
    return String(root._deviceHealth.state ?? "") === "loading"
      ? "Reading SMART health…" : ""
  }

  function _deviceHealthStatusLabel() {
    const label = String(root._deviceHealth.statusText ?? "").trim()
    if (label !== "") return label
    const state = String(root._deviceHealth.state ?? "")
    return state === "loading" ? "Checking SMART" : state === "ok" ? "Unknown" : "Unavailable"
  }

  // Repository rows from the same fields the clipboard card shows. A real
  // probe always names a branch or reports detached; anything else adds no
  // rows, so a plain folder card stays unchanged.
  function _gitTimeLabel(stamp) {
    const epoch = parseInt(String(stamp ?? "").trim(), 10)
    if (isNaN(epoch) || epoch <= 0) return ""
    const date = new Date(epoch * 1000)
    if (isNaN(date.getTime())) return ""
    const pad = value => (value < 10 ? "0" : "") + String(value)
    return date.getFullYear() + "-" + pad(date.getMonth() + 1) + "-" + pad(date.getDate())
      + " " + pad(date.getHours()) + ":" + pad(date.getMinutes())
  }

  function _gitPropertiesLines(git) {
    const rows = []
    if (!git || typeof git !== "object") return rows
    const branch = String(git.branch ?? "")
    const detached = git.detached === true
    if (branch === "" && !detached) return rows
    if (detached) {
      rows.push({ label: "Branch", value: "(detached)" })
    } else {
      rows.push({ label: "Branch", value: branch
        + (String(git.upstream ?? "") !== "" ? " \u2192 " + String(git.upstream) : "") })
    }
    const dirty = []
    const staged = Number(git.staged) || 0
    const unstaged = Number(git.unstaged) || 0
    if (staged > 0) dirty.push(staged + " staged")
    if (unstaged > 0) dirty.push(unstaged + " unstaged")
    rows.push({ label: "Status", value: dirty.length > 0 ? dirty.join(", ") : "clean" })
    const upstream = String(git.upstream ?? "")
    if (git.gone === true) {
      rows.push({ label: "Sync", value: "upstream gone" })
    } else if (upstream !== "") {
      const ahead = Number(git.ahead) || 0
      const behind = Number(git.behind) || 0
      const sync = []
      if (ahead > 0) sync.push("ahead " + ahead)
      if (behind > 0) sync.push("behind " + behind)
      rows.push({ label: "Sync", value: sync.length > 0 ? sync.join(", ") : "up to date" })
    }
    const hash = String(git.chash ?? "")
    if (hash !== "") {
      let subject = String(git.csubject ?? "")
      if (subject.length > 200) subject = subject.substring(0, 200) + "\u2026"
      rows.push({ label: "Commit", value: subject !== ""
        ? hash + " - " + subject : hash })
    }
    const when = root._gitTimeLabel(git.ctime)
    if (when !== "") rows.push({ label: "Date", value: when })
    const author = String(git.cauthor ?? "")
    const email = String(git.cemail ?? "").trim()
    if (author !== "" && email !== "") {
      rows.push({ label: "Author", value: author + " (" + email + ")" })
    } else if (author !== "") {
      rows.push({ label: "Author", value: author })
    } else if (email !== "") {
      rows.push({ label: "Author", value: email })
    }
    const remote = String(git.remote ?? "")
    if (remote !== "") rows.push({ label: "Remote", value: remote })
    return rows
  }

  function _propertiesLines(result, rootPath) {
    const lines = [
      { label: "Type", value: String(result.typeLabel ?? "") },
      { label: "Size", value: result.isDir === true ? "Folder" : FilePickerModel.formatSize(Number(result.size)) },
      { label: "Location", value: root._displayPath(String(result.parent ?? ""),
        rootPath) },
      { label: "Modified", value: root._modifiedLabel(result.modified) },
      { label: "Permissions", value: String(result.permissions ?? "") },
      { label: "Owner", value: String(result.owner ?? "") + " : " + String(result.group ?? "") }
    ]
    if (result.isSymlink === true) {
      const broken = result.broken === true
      lines.push({
        label: "Target",
        value: String(result.target ?? ""),
        error: broken,
        suffix: broken ? "(broken)" : ""
      })
    }
    const gitLines = root._gitPropertiesLines(result.git)
    for (let i = 0; i < gitLines.length; i++) lines.push(gitLines[i])
    return lines
  }

  // The editable half is derived from the stat reply alone: the x bit belongs
  // to files, a name belongs to every entry but the filesystem root, and the
  // backend has the final say on both.
  function _propertiesPrompt(result, path, rootPath, pane) {
    const isDir = result.isDir === true
    const name = String(result.name ?? "")
    return {
      kind: "properties",
      title: "Properties",
      message: name,
      input: false,
      lines: root._propertiesLines(result, rootPath),
      accept: "Close",
      editable: true,
      path: path,
      pane: pane === "split" ? "split" : "main",
      rootPath: String(rootPath ?? ""),
      name: name,
      isDir: isDir,
      mode: Number(result.mode) || 0,
      permissions: String(result.permissions ?? ""),
      // The backend answers whether this process (or the elevated session)
      // can actually change the mode; the popup never guesses from a path.
      // Directories and symbolic links are presented as executable and
      // locked: the box states what the row can do, not a mode bit the
      // filesystem would refuse to change. The request itself is never sent
      // for them, and no permission is altered to make the picture true.
      executable: isDir || result.isSymlink === true || result.executable === true,
      supportsExecutable: !isDir && result.isSymlink !== true
        && result.executableEditable === true,
      executableReason: isDir
        ? "Folders cannot be made executable here"
        : result.isSymlink === true
          ? "Symbolic links take their permissions from the target"
          : result.executableEditable !== true
            ? (root._isRemoteUri(path)
              ? "This location does not report POSIX permissions"
              : "You do not own this file")
            : "",
      busy: false
    }
  }

  function _appendPropertiesContents(path, generation) {
    root._request("usage", { path: path, replaceKey: "properties" }, usage => {
      if (generation !== root._propertiesGen || !root.promptOpen
          || root.prompt.kind !== "properties") return
      if (String(root.prompt.path ?? "") !== path) return
      const lines = (root.prompt.lines ?? []).filter(line => line.label !== "Contents")
      lines.push({
        label: "Contents",
        value: usage.truncated === true
          ? "More than " + usage.files + " files"
          : usage.files + " files, " + usage.folders + " folders, "
            + FilePickerModel.formatSize(Number(usage.bytes))
      })
      root.prompt = Object.assign({}, root.prompt, { lines: lines })
    }, function() {})
  }

  function _showPropertiesFor(path, rootPath, pane) {
    const generation = ++root._propertiesGen
    const targetPane = pane === "split" ? "split" : "main"
    root._request("stat", { path: path, countChildren: false, replaceKey: "properties" }, result => {
      if (generation !== root._propertiesGen || root.promptOpen) return
      root.prompt = root._propertiesPrompt(result, path, rootPath, targetPane)
      root.promptOpen = true
      if (result.isDir === true) root._appendPropertiesContents(path, generation)
    }, error => {
      if (generation === root._propertiesGen) root._showNotice(error.message ?? "Could not read properties", true)
    })
  }

  // Re-read an open Properties popup after the directory watcher reports a
  // change to the entry or its folder, so chmod/rename elsewhere cannot leave
  // the card describing a previous state.
  property bool _propertiesRefreshPending: false

  function _refreshPropertiesPrompt() {
    root._propertiesRefreshPending = false
    if (!root.promptOpen || root.prompt.kind !== "properties"
        || root.prompt.busy === true) return
    const path = String(root.prompt.path ?? "")
    if (path === "") return
    const generation = ++root._propertiesGen
    const pane = String(root.prompt.pane ?? "main")
    const rootPath = String(root.prompt.rootPath ?? "")
    root._request("stat", { path: path, countChildren: false, replaceKey: "properties" }, result => {
      if (generation !== root._propertiesGen || !root.promptOpen
          || root.prompt.kind !== "properties") return
      if (String(root.prompt.path ?? "") !== path) return
      root.prompt = Object.assign({}, root.prompt,
        root._propertiesPrompt(result, path, rootPath, pane))
      if (result.isDir === true) root._appendPropertiesContents(path, generation)
    }, function() {})
  }

  function _refreshPropertiesFromEvent(folder) {
    if (!root.promptOpen || root.prompt.kind !== "properties") return
    const changed = String(folder ?? "")
    const path = String(root.prompt.path ?? "")
    const parent = path.lastIndexOf("/") > 0 ? path.slice(0, path.lastIndexOf("/")) : "/"
    if (changed !== parent) return
    if (root._propertiesRefreshPending) return
    root._propertiesRefreshPending = true
    Qt.callLater(root._refreshPropertiesPrompt)
  }

  // Applied immediately: the reply is the new mode, and the visible
  // Permissions line follows it. A failed write restores the previous state.
  function _setPropertiesExecutable(checked) {
    if (!root.promptOpen || root.prompt.kind !== "properties"
        || root.prompt.busy === true || root.prompt.supportsExecutable !== true) return
    const path = String(root.prompt.path ?? "")
    if (path === "") return
    const previous = root.prompt.executable === true
    const target = checked === true
    if (target === previous) return
    root.prompt = Object.assign({}, root.prompt, { executable: target,
      busy: true })
    root._mutate("setExecutable", { path: path, executable: target }, result => {
      if (!root.promptOpen || root.prompt.kind !== "properties"
          || String(root.prompt.path ?? "") !== path) return
      const permissions = String(result.permissions ?? root.prompt.permissions)
      const lines = (root.prompt.lines ?? []).map(line => line.label === "Permissions"
        ? Object.assign({}, line, { value: permissions }) : line)
      root.prompt = Object.assign({}, root.prompt, {
        executable: result.executable === true,
        mode: Number(result.mode) || root.prompt.mode,
        permissions: permissions,
        lines: lines,
        busy: false
      })
    }, error => {
      if (!root.promptOpen || root.prompt.kind !== "properties") return
      // A failure is reported through the shared notice stack. The popup
      // must not grow an inline line that moves its buttons under the
      // pointer while the user is still reading it.
      root._showNotice(String(error.message ?? "Could not change the executable bit"), true)
      root.prompt = Object.assign({}, root.prompt, { executable: previous,
        busy: false })
    })
  }

  function _copyPropertiesPath() {
    if (!root.promptOpen || root.prompt.kind !== "properties") return
    const path = root._displayPath(String(root.prompt.path ?? ""),
      String(root.prompt.rootPath ?? ""))
    if (path === "") return
    Quickshell.clipboardText = path
    // Copying is the card's last action: it closes after the write so the
    // notice is the only thing left on screen.
    root._dismissPrompt()
    root._showNotice("Copied path")
  }

  function _closeMenus() {
    if (contextMenu.open) contextMenu.close()
    root.menuOpen = false
  }

  // --------------------------------------------------------------- path / view

  function _openPathEditor(pane) {
    root.pathPane = pane === "split" ? "split" : "main"
    if (root.pathPane === "split") {
      root.activePane = "split"
      if (root.splitSearchOpen) root._closeSplitSearch(false)
    } else {
      root.activePane = "main"
      if (root.searchOpen) root._closeSearch(false)
    }
    root.pathDraft = root.pathPane === "split"
      ? (root.splitRootBrowseActive ? root.splitDisplayPath : root.splitDir)
      : (root.rootBrowseActive ? root.rootDisplayPath : root.dir)
    root.pathEditing = true
    Qt.callLater(function() {
      const field = root.pathPane === "split" ? splitPathField : pathField
      field.grabFocus()
      field.input.selectAll()
    })
  }

  // A file manager should accept the URI its clipboard and file handles use.

  function _acceptPath() {
    const draft = String(root.pathDraft ?? "").trim()
    const pane = root.pathPane
    if (root._isRemoteUri(draft)) {
      root.pathEditing = false
      if (pane === "split") {
        if (draft !== root.splitDir) root._loadSplitDir(draft, true)
        else root._focusView()
      } else if (draft !== root.dir) {
        root._openPath(draft)
      } else {
        root._focusView()
      }
      return
    }
    const uriPath = Listing.pathFromFileUri(draft)
    // A file URI that is not local must not be mistaken for a relative path.
    if (uriPath === "" && /^file:/i.test(draft)) {
      root.pathEditing = false
      root._showNotice("Only local file links can be opened", true)
      return
    }
    const expanded = uriPath !== "" ? uriPath : FilePickerModel.expandHome(draft, Paths.home)
    let path = Listing.normalizeLocation(expanded,
      pane === "split"
        ? (root.splitRootBrowseActive ? root.splitDisplayPath : root.splitDir)
        : (root.rootBrowseActive ? root.rootDisplayPath : root.dir))
    if (pane === "split" && root.splitRootBrowseActive) {
      const base = root._splitRootBrowsePath
      if (!(path === base || path.startsWith(base + "/")))
        path = base + (path === "/" ? "" : path)
    } else if (pane !== "split" && root.rootBrowseActive) {
      const base = root._rootBrowsePath
      if (!(path === base || path.startsWith(base + "/")))
        path = base + (path === "/" ? "" : path)
    }
    root.pathEditing = false
    if (pane === "split") {
      if (path !== "" && path !== root.splitDir) root._loadSplitDir(path, true)
      else root._focusView()
      return
    }
    if (path !== "" && path !== root.dir) root._openPath(path)
    else root._focusView()
  }

  function _closePathEditor() {
    root.pathEditing = false
    root._focusView()
  }

  function _cycleView(delta, pane) {
    const targetPane = pane === "split" || (pane === undefined && root.splitFocused)
      ? "split" : "main"
    if (targetPane === "split"
        ? (root.splitSearchOpen && root.splitQueryMode === "search")
        : (root.searchOpen && root.queryMode === "search")) return
    const order = ["icons", "list", "details"]
    const current = targetPane === "split" ? root.splitBaseViewMode : root.mainViewMode
    const at = Math.max(0, order.indexOf(String(current)))
    const next = order[(at + delta + order.length) % order.length]
    root._chooseView(next, targetPane === "split")
  }

  function _setView(view, pane) {
    const targetPane = pane === "split" || (pane === undefined && root.splitFocused)
      ? "split" : "main"
    // Search results are always Details, so the view choice waits until the
    // search closes; Filter keeps whichever view is active.
    if (targetPane === "split"
        ? (root.splitSearchOpen && root.splitQueryMode === "search")
        : (root.searchOpen && root.queryMode === "search")) return
    root._chooseView(view, targetPane === "split")
  }

  function _openColumnsMenu(point) {
    root._menuTarget = { kind: "columns" }
    root._menuEntries = root.detailColumnDefs
      .filter(column => column.key !== "git" || root.gitColumnAllowed)
      .map(column => ({
        label: column.menuLabel ?? column.label,
        indicator: "check",
        checked: root.prefs.columnVisible[column.key] !== false,
        payload: "column:" + column.key
      }))
    root.menuOpen = true
    contextMenu.openAt(point.x, point.y)
  }

  // Drop a dragged header on the column under the pointer. Hidden columns keep
  // their relative order at the end so re-enabling one does not disturb the
  // arrangement the user just made.
  function _reorderDetailColumn(key, sceneX, pane) {
    const header = pane === "split" && typeof splitDetailsHeader !== "undefined"
      ? splitDetailsHeader : (typeof detailsHeader !== "undefined" ? detailsHeader : null)
    if (key === "" || header === null) return
    const columns = root.visibleDetailColumns
    if (columns.length < 2) return
    const order = columns.map(column => column.key)
    const from = order.indexOf(key)
    if (from < 0) return
    const at = root._columnDropIndex(sceneX, pane)
    if (at < 0) return
    order.splice(from, 1)
    order.splice(Math.max(0, Math.min(order.length, at)), 0, key)
    const hidden = (Array.isArray(root.prefs.columnOrder) ? root.prefs.columnOrder : [])
      .filter(columnKey => !order.includes(columnKey))
    root.controller.app.setPref("columnOrder", order.concat(hidden))
  }

  function _columnDropIndex(sceneX, pane) {
    const split = pane === "split" && typeof splitDetailsHeader !== "undefined"
    if (!split && typeof detailsHeader === "undefined") return -1
    const header = split ? splitDetailsHeader : detailsHeader
    const columns = root.visibleDetailColumns
    const local = header.mapFromItem(content, sceneX, 0).x
    const iconSize = split ? root.splitRowIconSize : root.rowIconSize
    const chevronWidth = root._treeChevronSlotWidth(split)
    const nameWidth = split ? root.splitNameColumnWidth : root.nameColumnWidth
    let edge = chevronWidth + iconSize + Ui.s + nameWidth + Ui.s
    for (let i = 0; i < columns.length; i++) {
      const width = root._detailColumnWidth(columns[i].key)
      if (local < edge + width + Ui.s / 2) return i
      edge += width + Ui.s
    }
    return columns.length - 1
  }

  function _toggleColumn(key) {
    const next = Object.assign({}, root.prefs.columnVisible)
    next[key] = next[key] === false
    root.controller.app.setPref("columnVisible", next)
  }

  function _setSort(key, pane) {
    const targetPane = pane === "split" || (pane === undefined && root.splitFocused)
      ? "split" : "main"
    const currentKey = targetPane === "split" ? root.splitSortKey : root.prefs.sortKey
    const currentDescending = targetPane === "split"
      ? root.splitSortDescending : root.prefs.sortDescending === true
    root._focusPane(targetPane)
    root._focusView()
    if (currentKey === key) {
      root.controller.app.setPref(targetPane === "split"
        ? "splitSortDescending" : "sortDescending", currentDescending !== true)
    } else {
      root.controller.app.setPref(targetPane === "split" ? "splitSortKey" : "sortKey", key)
      root.controller.app.setPref(targetPane === "split"
        ? "splitSortDescending" : "sortDescending", false)
    }
    if (targetPane === "split") {
      root._rebuildSplit()
      root._pruneSplitSelection()
    } else {
      root._rebuild()
      root._pruneSelection()
    }
  }

  function _setGroup(key, pane) {
    const targetPane = pane === "split" || (pane === undefined && root.splitFocused)
      ? "split" : "main"
    const clean = Grouping.normalizeGroupKey(key)
    root._focusPane(targetPane)
    root._focusView()
    root.controller.app.setPref(targetPane === "split" ? "splitGroupKey" : "groupKey", clean)
    if (targetPane === "split") {
      root._rebuildSplit()
      root._pruneSplitSelection()
    } else {
      root._rebuild()
      root._pruneSelection()
    }
  }

  function _sortKeyLabel(key) {
    if (key === "name") return "Name"
    if (key === "size") return "Size"
    if (key === "modified") return "Modified"
    if (key === "created") return "Created"
    if (key === "type") return "Type"
    if (key === "git") return "Git"
    return "Name"
  }

  // One sidebar toggle action for the keyboard and the settings switch. Only
  // the requested preference is written; effective visibility follows from it
  // and live geometry. A show request that geometry cannot fulfill says so
  // instead of starting a transition that would be immediately reversed.
  function _setSidebarOpen(open) {
    const shown = open === true
    const wasRequested = root.sidebarRequested
    if (!shown) sidebarPanelReveal.close()
    root.controller.app.setPref("sidebarOpen", shown)
    if (shown && !wasRequested && !root.sidebarEffective)
      root._showNotice("Not enough space to show the sidebar")
  }

  function _toggleSidebar() {
    root._setSidebarOpen(root.prefs.sidebarOpen !== true)
  }

  // One visibility action for the keyboard toggle and the Settings row. The
  // focused pane owns the write, and the listing is rebuilt with the same
  // pref the backend was asked to list.
  function _setHiddenShown(shown, pane) {
    const show = shown === true
    const split = pane === "split" || (pane === undefined && root.splitFocused)
    if (split) {
      root.controller.app.setPref("splitShowHidden", show)
      root._clearTreeCache(true)
      root._rebuildSplit()
      root._pruneSplitSelection()
      if (root.splitSearchOpen && root.splitQueryMode === "search"
          && root.splitSearchQuery.trim() !== "")
        root._runSearch("split")
      return
    }
    root.controller.app.setPref("showHidden", show)
    root._clearTreeCache(false)
    root._rebuild()
    root._pruneSelection()
    // A streamed search was walked with the old visibility rule. Start a new
    // generation now; the old batches are invalidated by _searchGen.
    if (root.searchOpen && root.queryMode === "search"
        && root.searchQuery.trim() !== "")
      root._runSearch()
  }

  function _toggleHidden() {
    root._setHiddenShown(!root.focusShowHidden)
  }

  // Empty-space double-click is configurable. Select all stays the default;
  // Toggle hidden files and Open terminal reuse the existing actions.
  function _emptyDoubleClickEntries() {
    return [
      { id: "selectAll", label: "Select all" },
      { id: "toggleHidden", label: "Toggle hidden files" },
      { id: "openTerminal", label: "Open terminal" }
    ]
  }

  function _emptyDoubleClickLabel(value) {
    const key = String(value ?? "selectAll")
    const entries = root._emptyDoubleClickEntries()
    for (let i = 0; i < entries.length; i++) {
      if (entries[i].id === key) return entries[i].label
    }
    return "Select all"
  }

  function _runEmptyDoubleClick(pane) {
    const split = pane === "split"
    const action = String(root.prefs.emptyDoubleClick ?? "selectAll")
    if (action === "toggleHidden") {
      const shown = split ? root.splitShowHidden : root.prefs.showHidden === true
      root._setHiddenShown(!shown, split ? "split" : "main")
      return
    }
    if (action === "openTerminal") {
      if (root.trashOpen) {
        root._showNotice("A terminal cannot open the Trash", true)
        return
      }
      if (split ? root.splitRootBrowseActive : root.rootBrowseActive) {
        root._showNotice("A terminal cannot enter the root-only view", true)
        return
      }
      root._openTerminal(split ? root.splitDir : root.dir)
      return
    }
    if (split) root._selectAllSplit()
    else root._selectAll()
  }

  // The scroll view that currently presents `pane`, for viewport anchoring.
  function _zoomViewFor(pane) {
    const split = pane === "split"
    const mode = split ? root.splitViewMode : root.mainViewMode
    return root._viewForMode(mode, split)
  }

  // Remember the row under the viewport's top-left corner and how far it has
  // scrolled inside its cell. Both views re-layout when the cell pitch
  // changes; restoring that pair keeps the same content on screen instead of
  // jumping to the top or to an arbitrary row.
  function _zoomAnchorFor(pane) {
    const view = root._zoomViewFor(pane)
    if (view === null || view === undefined || typeof view.indexAt !== "function")
      return null
    const index = view.indexAt(view.contentX + 2, view.contentY + 2)
    if (index < 0) return null
    const item = view.itemAtIndex(index)
    if (item === null || item === undefined || item.height <= 0) return null
    return { pane: pane, index: index,
      fraction: Math.max(0, Math.min(1, (view.contentY - item.y) / item.height)) }
  }

  function _restoreZoomAnchor(anchor) {
    if (anchor === null) return
    const view = root._zoomViewFor(anchor.pane)
    if (view === null || view === undefined) return
    // Beginning, spelled 0 in both ListView and GridView.
    view.positionViewAtIndex(anchor.index, 0)
    const item = view.itemAtIndex(anchor.index)
    if (item !== null && item !== undefined && item.height > 0)
      view.contentY += anchor.fraction * item.height
  }

  // A Ctrl+wheel burst changes the display on every event but writes the
  // preference once, after the burst settles. The view's existing rows,
  // selection, focus and throttle remain untouched between steps.
  function _zoomBy(delta, pane) {
    const targetPane = pane === "split" || (pane === undefined && root.splitFocused)
      ? "split" : "main"
    const current = targetPane === "split" ? root.splitZoom : root.zoom
    const next = Math.max(-3, Math.min(6, current + delta))
    if (next === current) return
    const base = targetPane === "split"
      ? (Number.isFinite(Number(root.prefs.splitZoom))
        ? Number(root.prefs.splitZoom) : Number(root.prefs.zoom) || 0)
      : Number(root.prefs.zoom) || 0
    const anchor = root._zoomAnchorFor(targetPane)
    if (targetPane === "split") root._splitZoomDisplayAdjust = next - base
    else root._zoomDisplayAdjust = next - base
    // The cells change size in this frame; the row positions settle after the
    // layout pass, so the anchor is restored on the next loop turn.
    if (anchor !== null)
      Qt.callLater(function() { root._restoreZoomAnchor(anchor) })
    if (!zoomCommitTimer.running) zoomCommitTimer.start()
  }

  // Translate wheel motion into whole zoom steps. A high-resolution wheel or
  // trackpad reports fractions of a notch; accumulating them here keeps a
  // slow spin from being rounded to zero and a fast one from overshooting.
  function _zoomWheel(wheel, pane) {
    const angle = Number(wheel?.angleDelta?.y ?? 0)
    const pixel = Number(wheel?.pixelDelta?.y ?? 0)
    const delta = angle !== 0 ? angle / 120 : pixel / 60
    if (delta === 0) return
    root._zoomWheelAccumulator += delta
    const steps = Math.trunc(root._zoomWheelAccumulator)
    if (steps === 0) return
    root._zoomWheelAccumulator -= steps
    root._zoomBy(steps, pane)
  }

  function _flushZoom() {
    if (root._zoomDisplayAdjust !== 0) {
      const adjust = root._zoomDisplayAdjust
      const base = Number(root.prefs.zoom) || 0
      const next = Math.max(-3, Math.min(6, base + adjust))
      // The preference write lands before the adjustment clears, so the
      // displayed zoom never visits the old value for a frame.
      if (next !== base) root.controller.app.setPref("zoom", next)
      root._zoomDisplayAdjust = 0
    }
    if (root._splitZoomDisplayAdjust !== 0) {
      const adjust = root._splitZoomDisplayAdjust
      const base = Number.isFinite(Number(root.prefs.splitZoom))
        ? Number(root.prefs.splitZoom) : Number(root.prefs.zoom) || 0
      const next = Math.max(-3, Math.min(6, base + adjust))
      if (next !== base) root.controller.app.setPref("splitZoom", next)
      root._splitZoomDisplayAdjust = 0
    }
  }

  function _resetZoom(pane) {
    const targetPane = pane === "split" || (pane === undefined && root.splitFocused)
      ? "split" : "main"
    if (targetPane === "split") root._splitZoomDisplayAdjust = 0
    else root._zoomDisplayAdjust = 0
    root.controller.app.setPref(targetPane === "split" ? "splitZoom" : "zoom", 0)
  }

  function _resizeSidebar(x) {
    root.sidebarWidth = Math.max(140, Math.min(360, x))
  }

  function _commitSidebarWidth() {
    root.controller.app.setPref("sidebarWidth", Math.round(root.sidebarWidth))
  }

  function _resizePreview(sceneX) {
    const delta = sceneX - root._previewResizeSceneX
    root.previewWidth = Math.max(180, Math.min(460,
      root._previewResizeStartWidth - delta))
  }

  function _commitPreviewWidth() {
    root.controller.app.setPref("previewWidth", Math.round(root.previewWidth))
  }

  function _beginColumnResize(key, sceneX, startWidth) {
    root._columnKey = key
    root._columnStartX = sceneX
    root._columnStartWidth = startWidth
  }

  function _moveColumnResize(sceneX) {
    if (root._columnKey === "") return
    const delta = sceneX - root._columnStartX
    if (root._columnKey === "name") {
      root.nameColumnWidthPref = Math.max(120, Math.min(320,
        root._columnStartWidth + delta))
      return
    }
    const width = Math.max(64, Math.min(320, root._columnStartWidth + delta))
    if (root._columnKey === "size") root.sizeColumnWidth = width
    else if (root._columnKey === "type") root.typeColumnWidth = width
    else if (root._columnKey === "path") root.pathColumnWidth = width
    else if (root._columnKey === "modified") root.modifiedColumnWidth = width
    else if (root._columnKey === "git") root.gitColumnWidth = width
    else if (root._columnKey === "permissions") root.permissionsColumnWidth = width
    else if (root._columnKey === "octal") root.octalColumnWidth = width
    else if (root._columnKey === "owner") root.ownerColumnWidth = width
    else if (root._columnKey === "group") root.groupColumnWidth = width
    else if (root._columnKey === "created") root.createdColumnWidth = width
  }

  function _endColumnResize() {
    if (root._columnKey === "") return
    root._columnKey = ""
    root.controller.app.setPref("columns", {
      name: root.nameColumnWidthPref,
      size: root.sizeColumnWidth,
      type: root.typeColumnWidth,
      path: root.pathColumnWidth,
      modified: root.modifiedColumnWidth,
      git: root.gitColumnWidth,
      permissions: root.permissionsColumnWidth,
      octal: root.octalColumnWidth,
      owner: root.ownerColumnWidth,
      group: root.groupColumnWidth,
      created: root.createdColumnWidth
    })
  }

  // ----------------------------------------------------------------- scroll
  // Wheel scrolling lives in the WheelBoost instances below
  // (mainWheelBoost / splitWheelBoost); per-pane steps and the
  // compact-list column walk are their bindings.

  // -------------------------------------------------------------- rubber band

  function _listRowsPerColumn(split) {
    const view = split ? splitCompactList : compactList
    const rowH = split ? root.splitRowHeight : root.rowHeight
    return Math.max(1, Math.floor(view.height / rowH))
  }

  function _groupedRowIndexAt(split, host, x, y) {
    const mode = split ? root.splitViewMode : root.mainViewMode
    const view = root._viewForMode(mode, split)
    if (!view) return -1
    const p = view.mapFromItem(host, x, y)
    if (p.x < 0 || p.y < 0 || p.x >= view.width || p.y >= view.height) return -1
    const chunkIndex = view.indexAt(p.x + view.contentX, p.y + view.contentY)
    if (chunkIndex < 0) return -1
    const item = view.itemAtIndex(chunkIndex)
    const meta = (split ? root._splitChunks : root._mainChunks)[chunkIndex]
    if (!item || !meta || meta.chunkCount <= 0) return -1
    const local = item.mapFromItem(host, x, y)
    const headerH = meta.showHeader
      ? (split ? root.splitGroupHeaderHeight : root.groupHeaderHeight) : 0
    const innerY = local.y - headerH
    if (innerY < 0 || local.x < 0 || local.x >= item.width) return -1
    if (mode === "icons") {
      const cellW = split ? root.splitCellWidth : root.cellWidth
      const cellH = split ? root.splitCellHeight : root.cellHeight
      const cols = Math.max(1, Math.floor(item.width / cellW))
      const col = Math.floor(local.x / cellW)
      const row = Math.floor(innerY / cellH)
      if (col < 0 || col >= cols || row < 0) return -1
      const localX = local.x - col * cellW
      const localY = innerY - row * cellH
      if (localX < 3 || localY < 3 || localX >= cellW - 3 || localY >= cellH - 3)
        return -1
      const idx = row * cols + col
      if (idx >= meta.chunkCount) return -1
      return root._interactiveRowIndex(meta.firstDisplayIndex + idx, split)
    }
    const colW = split ? root.splitListColumnWidth : root.listColumnWidth
    const rowH = split ? root.splitRowHeight : root.rowHeight
    const cols = Math.max(1, Math.floor(item.width / colW))
    const rows = FileListLayout.balancedRowsPerCol(meta.chunkCount, cols)
    const col = Math.floor(local.x / colW)
    const row = Math.floor(innerY / rowH)
    if (col < 0 || col >= cols || row < 0 || row >= rows) return -1
    const idx = col * rows + row
    if (idx >= meta.chunkCount) return -1
    return root._interactiveRowIndex(meta.firstDisplayIndex + idx, split)
  }

  function _groupedRubberRows(view, split, host, x0, y0, x1, y1, picked, pickedKeys) {
    if (!view) return
    const a = view.mapFromItem(host, x0, y0)
    const b = view.mapFromItem(host, x1, y1)
    const left = Math.min(a.x, b.x)
    const right = Math.max(a.x, b.x)
    const top = Math.min(a.y, b.y)
    const bottom = Math.max(a.y, b.y)
    const first = view.indexAt(view.contentX + 2, view.contentY + 2)
    const last = view.indexAt(view.contentX + 2,
      view.contentY + Math.max(1, view.height - 2))
    if (first < 0 && last < 0) return
    const lo = first < 0 ? last : Math.min(first, last < 0 ? first : last)
    const hi = last < 0 ? first : Math.max(first, last)
    const chunks = split ? root._splitChunks : root._mainChunks
    const rowsOnScreen = split ? root._splitViewModelRows : root._viewModelRows
    const mode = split ? root.splitViewMode : root.mainViewMode
    const start = Math.max(0, lo - 1)
    const end = Math.min(chunks.length - 1, hi + 1)
    for (let ci = start; ci <= end; ci++) {
      const item = view.itemAtIndex(ci)
      const meta = chunks[ci]
      if (!item || !meta || meta.chunkCount <= 0) continue
      const itemOrigin = item.mapToItem(host, 0, 0)
      const ix0 = Math.max(left, itemOrigin.x)
      const ix1 = Math.min(right, itemOrigin.x + item.width)
      const iy0 = Math.max(top, itemOrigin.y)
      const iy1 = Math.min(bottom, itemOrigin.y + item.height)
      if (ix0 >= ix1 || iy0 >= iy1) continue
      const headerH = meta.showHeader
        ? (split ? root.splitGroupHeaderHeight : root.groupHeaderHeight) : 0
      const lx0 = ix0 - itemOrigin.x
      const lx1 = ix1 - itemOrigin.x
      const ly0 = Math.max(0, iy0 - itemOrigin.y - headerH)
      const ly1 = iy1 - itemOrigin.y - headerH
      if (ly1 <= 0) continue
      if (mode === "icons") {
        const cellW = split ? root.splitCellWidth : root.cellWidth
        const cellH = split ? root.splitCellHeight : root.cellHeight
        const cols = Math.max(1, Math.floor(item.width / cellW))
        const firstCol = Math.max(0, Math.floor(lx0 / cellW))
        const lastCol = Math.min(cols - 1, Math.floor((lx1 - 0.001) / cellW))
        const firstRow = Math.max(0, Math.floor(ly0 / cellH))
        const lastRow = Math.max(firstRow, Math.floor((ly1 - 0.001) / cellH))
        for (let r = firstRow; r <= lastRow; r++) {
          for (let c = firstCol; c <= lastCol; c++) {
            const idx = r * cols + c
            if (idx >= meta.chunkCount) continue
            const row = rowsOnScreen[meta.firstDisplayIndex + idx]
            if (!root._isRealDisplayRow(row)) continue
            picked.push(row.path)
            pickedKeys.push(root._rowIdentity(row))
          }
        }
      } else {
        const colW = split ? root.splitListColumnWidth : root.listColumnWidth
        const rowH = split ? root.splitRowHeight : root.rowHeight
        const cols = Math.max(1, Math.floor(item.width / colW))
        const rows = FileListLayout.balancedRowsPerCol(meta.chunkCount, cols)
        const firstCol = Math.max(0, Math.floor(lx0 / colW))
        const lastCol = Math.min(cols - 1, Math.floor((lx1 - 0.001) / colW))
        const firstRow = Math.max(0, Math.floor(ly0 / rowH))
        const lastRow = Math.min(rows - 1, Math.floor((ly1 - 0.001) / rowH))
        for (let c = firstCol; c <= lastCol; c++) {
          for (let r = firstRow; r <= lastRow; r++) {
            const idx = c * rows + r
            if (idx >= meta.chunkCount) continue
            const row = rowsOnScreen[meta.firstDisplayIndex + idx]
            if (!root._isRealDisplayRow(row)) continue
            picked.push(row.path)
            pickedKeys.push(root._rowIdentity(row))
          }
        }
      }
    }
  }

  function _treeChevronHit(x, y, split) {
    const targetSplit = split === true
    if (!root._treeModeOn(targetSplit)) return null
    const index = targetSplit ? root._splitRowIndexAt(x, y) : root._rowIndexAt(x, y)
    if (index === null || index < 0) return null
    const rows = targetSplit ? root._splitViewModelRows : root._viewModelRows
    const row = rows[index]
    if (!row) return null
    let chevron = false
    if (row.isDir === true) {
      const view = targetSplit ? splitList : listView
      const host = targetSplit ? splitRubberBand : rubberBand
      const item = view.itemAtIndex(index)
      let localX = 0
      if (item) {
        localX = item.mapFromItem(host, x, y).x
      } else {
        const p = view.mapFromItem(host, x, y)
        localX = p.x + view.contentX
      }
      const indent = root._treeRowDepth(row, targetSplit) * root.treeIndentWidth
      const start = Ui.s + indent
      const end = start + root._treeChevronSlotWidth(targetSplit)
        + Math.max(4, root.chevronSize * 0.5)
      chevron = localX >= start && localX <= end && row.pending !== true
    }
    return { index: index, row: row, chevron: chevron }
  }

  function _rowIndexAt(x, y) {
    if (root.treeActive) {
      const p = listView.mapFromItem(rubberBand, x, y)
      if (p.x < 0 || p.y < 0 || p.x >= listView.width || p.y >= listView.height)
        return -1
      const index = listView.indexAt(p.x + listView.contentX, p.y + listView.contentY)
      if (index < 0 || index >= root._viewModelRows.length) return -1
      const row = root._viewModelRows[index]
      if (!row || row.groupHeader === true || row.collapsedPlaceholder === true)
        return -2
      if (row.pending === true) return null
      return index
    }
    if (root._paneGroupedGrid(false) && root.mainViewMode !== "details")
      return root._groupedRowIndexAt(false, rubberBand, x, y)
    if (root.mainViewMode === "icons") {
      const p = gridView.mapFromItem(rubberBand, x, y)
      if (p.x < 0 || p.y < 0 || p.x >= gridView.width || p.y >= gridView.height) return -1
      const columns = Math.max(1, Math.floor(gridView.width / root.cellWidth))
      // Names that do not shadow this function's x/y parameters: V4 resolves
      // the shadowed pair eagerly and the whole hit test then fails.
      const cellX = p.x + gridView.contentX - gridView.originX
      const cellY = p.y + gridView.contentY - gridView.originY
      const col = Math.floor(cellX / root.cellWidth)
      const row = Math.floor(cellY / root.cellHeight)
      // The right edge can hold less than one cell's width; a column index
      // there belongs to no cell. Without this guard, index arithmetic turns
      // that blank strip into the first entry of the following row.
      if (col < 0 || col >= columns || row < 0) return -1
      // The tile paints inside a 3px inset of its cell. That inset is the gap
      // between neighbouring entries, so a click there is empty space: it
      // clears the selection and starts a rubber band instead of picking a
      // tile whose artwork was not under the pointer.
      const localX = cellX - col * root.cellWidth
      const localY = cellY - row * root.cellHeight
      if (localX < 3 || localY < 3
          || localX >= root.cellWidth - 3 || localY >= root.cellHeight - 3)
        return -1
      const index = row * columns + col
      return root._interactiveRowIndex(index, false)
    }
    if (root.listActive) {
      const q = compactList.mapFromItem(rubberBand, x, y)
      if (q.x < 0 || q.y < 0 || q.x >= compactList.width
          || q.y >= compactList.height) return -1
      const col = Math.floor((q.x + compactList.contentX
        - compactList.originX) / root.listColumnWidth)
      const row = Math.floor((q.y + compactList.contentY
        - compactList.originY) / root.rowHeight)
      const index = col * root._listRowsPerColumn(false) + row
      return root._interactiveRowIndex(index, false)
    }
    const p = listView.mapFromItem(rubberBand, x, y)
    if (p.x < 0 || p.y < 0 || p.x >= listView.width || p.y >= listView.height) return -1
    if (root.mainGroupKey !== "none") {
      const index = listView.indexAt(p.x + listView.contentX,
        p.y + listView.contentY)
      return index < 0 ? -1 : root._interactiveRowIndex(index, false)
    }
    const index = Math.floor((p.y + listView.contentY - listView.originY) / root.rowHeight)
    return root._interactiveRowIndex(index, false)
  }

  function _detailsRubberRows(view, rowsOnScreen, minY, maxY, picked, pickedKeys) {
    if (!view) return
    const contentX = view.contentX + 2
    const first = view.indexAt(contentX, view.contentY + Math.max(1, minY))
    const last = view.indexAt(contentX, view.contentY + Math.min(
      Math.max(1, view.height - 1), Math.max(1, maxY)))
    if (first < 0 && last < 0) return
    const a = first < 0 ? last : first
    const b = last < 0 ? first : last
    const start = Math.max(0, Math.min(a, b) - 1)
    const end = Math.min(rowsOnScreen.length - 1, Math.max(a, b) + 1)
    for (let i = start; i <= end; i++) {
      const item = view.itemAtIndex(i)
      if (!item || item.height <= 0) continue
      const top = item.mapToItem(view, 0, 0).y
      if (top + item.height <= minY || top >= maxY) continue
      const row = rowsOnScreen[i]
      if (!root._isRealDisplayRow(row)) continue
      picked.push(row.path)
      pickedKeys.push(root._rowIdentity(row))
    }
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
    const picked = []
    const pickedKeys = []
    const rowsOnScreen = root._viewModelRows
    if (root._paneGroupedGrid(false) && root.mainViewMode !== "details") {
      root._groupedRubberRows(root._viewForMode(root.mainViewMode, false), false,
        rubberBand, root._rubberStartX, root._rubberStartY, root._rubberX, root._rubberY,
        picked, pickedKeys)
    } else if (root.mainViewMode === "icons") {
      const a = gridView.mapFromItem(rubberBand, root._rubberStartX, root._rubberStartY)
      const b = gridView.mapFromItem(rubberBand, root._rubberX, root._rubberY)
      const left = Math.min(a.x, b.x)
      const right = Math.max(a.x, b.x)
      const top = Math.min(a.y, b.y) + gridView.contentY - gridView.originY
      const bottom = Math.max(a.y, b.y) + gridView.contentY - gridView.originY
      const columns = Math.max(1, Math.floor(gridView.width / root.cellWidth))
      const firstCol = Math.max(0,
        Math.floor((left + gridView.contentX - gridView.originX) / root.cellWidth))
      const lastCol = Math.max(0,
        Math.floor((right + gridView.contentX - gridView.originX) / root.cellWidth))
      const firstRow = Math.max(0, Math.floor(top / root.cellHeight))
      const lastRow = Math.max(0, Math.floor(bottom / root.cellHeight))
      for (let r = firstRow; r <= lastRow; r++) {
        for (let c = firstCol; c <= lastCol && c < columns; c++) {
          const index = r * columns + c
          const row = rowsOnScreen[index]
          if (root._isRealDisplayRow(row)) {
            picked.push(row.path)
            pickedKeys.push(root._rowIdentity(row))
          }
        }
      }
    } else if (root.listActive) {
      const a = compactList.mapFromItem(rubberBand,
        root._rubberStartX, root._rubberStartY)
      const b = compactList.mapFromItem(rubberBand, root._rubberX, root._rubberY)
      const left = Math.min(a.x, b.x)
      const right = Math.max(a.x, b.x)
      const top = Math.min(a.y, b.y) + compactList.contentY - compactList.originY
      const bottom = Math.max(a.y, b.y) + compactList.contentY - compactList.originY
      const rows = root._listRowsPerColumn(false)
      const firstCol = Math.max(0, Math.floor((left + compactList.contentX
        - compactList.originX) / root.listColumnWidth))
      const lastCol = Math.max(0, Math.floor((right + compactList.contentX
        - compactList.originX) / root.listColumnWidth))
      const firstRow = Math.max(0, Math.floor(top / root.rowHeight))
      const lastRow = Math.min(rows - 1, Math.floor(bottom / root.rowHeight))
      for (let c = firstCol; c <= lastCol; c++) {
        for (let r = firstRow; r <= lastRow; r++) {
          const index = c * rows + r
          const row = rowsOnScreen[index]
          if (root._isRealDisplayRow(row)) {
            picked.push(row.path)
            pickedKeys.push(root._rowIdentity(row))
          }
        }
      }
    } else if (root.mainGroupKey !== "none") {
      const a = listView.mapFromItem(rubberBand, root._rubberStartX, root._rubberStartY)
      const b = listView.mapFromItem(rubberBand, root._rubberX, root._rubberY)
      root._detailsRubberRows(listView, rowsOnScreen, Math.min(a.y, b.y),
        Math.max(a.y, b.y), picked, pickedKeys)
    } else {
      const a = listView.mapFromItem(rubberBand, root._rubberStartX, root._rubberStartY)
      const b = listView.mapFromItem(rubberBand, root._rubberX, root._rubberY)
      const top = Math.min(a.y, b.y) + listView.contentY - listView.originY
      const bottom = Math.max(a.y, b.y) + listView.contentY - listView.originY
      const first = Math.max(0, Math.floor(top / root.rowHeight))
      const last = Math.min(rowsOnScreen.length - 1,
        Math.floor(bottom / root.rowHeight))
      for (let i = first; i <= last; i++) {
        if (root._isRealDisplayRow(rowsOnScreen[i])) {
          picked.push(rowsOnScreen[i].path)
          pickedKeys.push(root._rowIdentity(rowsOnScreen[i]))
        }
      }
    }
    root._setSelection(pickedKeys, picked,
      pickedKeys.length > 0 ? pickedKeys[pickedKeys.length - 1] : "",
      picked.length > 0 ? picked[picked.length - 1] : "")
    root.anchorPath = picked.length > 0 ? picked[0] : ""
    root.anchorIndex = root.anchorPath !== ""
      ? root._anchorIndexForPath(root.anchorPath, false) : -1
  }

  function _rubberMove(x, y) {
    if (!root._rubberActive) return
    root._rubberX = x
    root._rubberY = y
    root._rubberSelect()
  }

  function _rubberEnd() {
    if (!root._rubberActive) return
    root._rubberActive = false
  }

  function _splitRowIndexAt(x, y) {
    if (root.splitTreeActive) {
      const p = splitList.mapFromItem(splitRubberBand, x, y)
      if (p.x < 0 || p.y < 0 || p.x >= splitList.width || p.y >= splitList.height)
        return -1
      const index = splitList.indexAt(p.x + splitList.contentX, p.y + splitList.contentY)
      if (index < 0 || index >= root._splitViewModelRows.length) return -1
      const row = root._splitViewModelRows[index]
      if (!row || row.groupHeader === true || row.collapsedPlaceholder === true)
        return -2
      if (row.pending === true) return null
      return index
    }
    if (root._paneGroupedGrid(true) && root.splitViewMode !== "details")
      return root._groupedRowIndexAt(true, splitRubberBand, x, y)
    if (root.splitViewMode === "icons") {
      const p = splitGrid.mapFromItem(splitRubberBand, x, y)
      if (p.x < 0 || p.y < 0 || p.x >= splitGrid.width || p.y >= splitGrid.height)
        return -1
      const columns = Math.max(1, Math.floor(splitGrid.width / root.splitCellWidth))
      const cellX = p.x + splitGrid.contentX - splitGrid.originX
      const cellY = p.y + splitGrid.contentY - splitGrid.originY
      const col = Math.floor(cellX / root.splitCellWidth)
      const row = Math.floor(cellY / root.splitCellHeight)
      if (col < 0 || col >= columns || row < 0) return -1
      const localX = cellX - col * root.splitCellWidth
      const localY = cellY - row * root.splitCellHeight
      if (localX < 3 || localY < 3
          || localX >= root.splitCellWidth - 3
          || localY >= root.splitCellHeight - 3)
        return -1
      const index = row * columns + col
      return root._interactiveRowIndex(index, true)
    }
    if (root.splitListActive) {
      const q = splitCompactList.mapFromItem(splitRubberBand, x, y)
      if (q.x < 0 || q.y < 0 || q.x >= splitCompactList.width
          || q.y >= splitCompactList.height) return -1
      const col = Math.floor((q.x + splitCompactList.contentX
        - splitCompactList.originX) / root.splitListColumnWidth)
      const row = Math.floor((q.y + splitCompactList.contentY
        - splitCompactList.originY) / root.splitRowHeight)
      const index = col * root._listRowsPerColumn(true) + row
      return root._interactiveRowIndex(index, true)
    }
    const p = splitList.mapFromItem(splitRubberBand, x, y)
    if (p.x < 0 || p.y < 0 || p.x >= splitList.width || p.y >= splitList.height)
      return -1
    if (root.splitGroupKey !== "none") {
      const index = splitList.indexAt(p.x + splitList.contentX,
        p.y + splitList.contentY)
      return index < 0 ? -1 : root._interactiveRowIndex(index, true)
    }
    const index = Math.floor((p.y + splitList.contentY - splitList.originY)
      / root.splitRowHeight)
    return root._interactiveRowIndex(index, true)
  }

  function _splitRubberBegin(x, y) {
    root.activePane = "split"
    root._focusView()
    root._splitRubberActive = true
    root._splitRubberStartX = x
    root._splitRubberStartY = y
    root._splitRubberX = x
    root._splitRubberY = y
    root._clearSplitSelection()
  }

  function _splitRubberSelect() {
    const picked = []
    const pickedKeys = []
    const rowsOnScreen = root._splitViewModelRows
    if (root._paneGroupedGrid(true) && root.splitViewMode !== "details") {
      root._groupedRubberRows(root._viewForMode(root.splitViewMode, true), true,
        splitRubberBand, root._splitRubberStartX, root._splitRubberStartY,
        root._splitRubberX, root._splitRubberY, picked, pickedKeys)
    } else if (root.splitViewMode === "icons") {
      const a = splitGrid.mapFromItem(splitRubberBand,
        root._splitRubberStartX, root._splitRubberStartY)
      const b = splitGrid.mapFromItem(splitRubberBand,
        root._splitRubberX, root._splitRubberY)
      const left = Math.min(a.x, b.x)
      const right = Math.max(a.x, b.x)
      const top = Math.min(a.y, b.y) + splitGrid.contentY - splitGrid.originY
      const bottom = Math.max(a.y, b.y) + splitGrid.contentY - splitGrid.originY
      const columns = Math.max(1, Math.floor(splitGrid.width / root.splitCellWidth))
      const firstCol = Math.max(0, Math.floor((left + splitGrid.contentX
        - splitGrid.originX) / root.splitCellWidth))
      const lastCol = Math.max(0, Math.floor((right + splitGrid.contentX
        - splitGrid.originX) / root.splitCellWidth))
      const firstRow = Math.max(0, Math.floor(top / root.splitCellHeight))
      const lastRow = Math.max(0, Math.floor(bottom / root.splitCellHeight))
      for (let r = firstRow; r <= lastRow; r++) {
        for (let c = firstCol; c <= lastCol && c < columns; c++) {
          const index = r * columns + c
          const row = rowsOnScreen[index]
          if (root._isRealDisplayRow(row)) {
            picked.push(row.path)
            pickedKeys.push(root._rowIdentity(row))
          }
        }
      }
    } else if (root.splitListActive) {
      const a = splitCompactList.mapFromItem(splitRubberBand,
        root._splitRubberStartX, root._splitRubberStartY)
      const b = splitCompactList.mapFromItem(splitRubberBand,
        root._splitRubberX, root._splitRubberY)
      const left = Math.min(a.x, b.x)
      const right = Math.max(a.x, b.x)
      const top = Math.min(a.y, b.y) + splitCompactList.contentY
        - splitCompactList.originY
      const bottom = Math.max(a.y, b.y) + splitCompactList.contentY
        - splitCompactList.originY
      const rows = root._listRowsPerColumn(true)
      const firstCol = Math.max(0, Math.floor((left + splitCompactList.contentX
        - splitCompactList.originX) / root.splitListColumnWidth))
      const lastCol = Math.max(0, Math.floor((right + splitCompactList.contentX
        - splitCompactList.originX) / root.splitListColumnWidth))
      const firstRow = Math.max(0, Math.floor(top / root.splitRowHeight))
      const lastRow = Math.min(rows - 1, Math.floor(bottom / root.splitRowHeight))
      for (let c = firstCol; c <= lastCol; c++) {
        for (let r = firstRow; r <= lastRow; r++) {
          const index = c * rows + r
          const row = rowsOnScreen[index]
          if (root._isRealDisplayRow(row)) {
            picked.push(row.path)
            pickedKeys.push(root._rowIdentity(row))
          }
        }
      }
    } else if (root.splitGroupKey !== "none") {
      const a = splitList.mapFromItem(splitRubberBand,
        root._splitRubberStartX, root._splitRubberStartY)
      const b = splitList.mapFromItem(splitRubberBand,
        root._splitRubberX, root._splitRubberY)
      root._detailsRubberRows(splitList, rowsOnScreen, Math.min(a.y, b.y),
        Math.max(a.y, b.y), picked, pickedKeys)
    } else {
      const a = splitList.mapFromItem(splitRubberBand,
        root._splitRubberStartX, root._splitRubberStartY)
      const b = splitList.mapFromItem(splitRubberBand,
        root._splitRubberX, root._splitRubberY)
      const top = Math.min(a.y, b.y) + splitList.contentY - splitList.originY
      const bottom = Math.max(a.y, b.y) + splitList.contentY - splitList.originY
      const first = Math.max(0, Math.floor(top / root.splitRowHeight))
      const last = Math.min(rowsOnScreen.length - 1,
        Math.floor(bottom / root.splitRowHeight))
      for (let i = first; i <= last; i++) {
        if (root._isRealDisplayRow(rowsOnScreen[i])) {
          picked.push(rowsOnScreen[i].path)
          pickedKeys.push(root._rowIdentity(rowsOnScreen[i]))
        }
      }
    }
    root._setSplitSelection(pickedKeys, picked,
      pickedKeys.length > 0 ? pickedKeys[pickedKeys.length - 1] : "",
      picked.length > 0 ? picked[picked.length - 1] : "")
    root.splitAnchorPath = picked.length > 0 ? picked[0] : ""
    root.splitAnchorIndex = root.splitAnchorPath !== ""
      ? root._anchorIndexForPath(root.splitAnchorPath, true) : -1
  }

  function _splitRubberMove(x, y) {
    if (!root._splitRubberActive) return
    root._splitRubberX = x
    root._splitRubberY = y
    root._splitRubberSelect()
  }

  function _splitRubberEnd() {
    if (!root._splitRubberActive) return
    root._splitRubberActive = false
    root._captureSplitTab()
  }

  // ----------------------------------------------------------------- keyboard

  function _queryFieldFocused() {
    return searchField.focused === true || splitSearchField.focused === true
  }

  function _focusView() {
    // Clicking any empty surface is also how the path editor gives up the
    // keyboard. The editor is part of the top bar, not a modal.
    if (root.pathEditing) root.pathEditing = false
    content.forceActiveFocus()
  }

  // The keypad Home key is a navigation shortcut to the user's home folder;
  // plain Home is left untouched for the listing's own key handling.
  function _isNumpadHome(event) {
    return event !== null && event !== undefined
      && event.key === Qt.Key_Home
      && (event.modifiers & Qt.KeypadModifier) !== 0
  }

  function _showNotice(message, isError) {
    const text = String(message ?? "")
    root.notice = text
    root.noticeError = isError === true
    if (text === "") return
    root._addNotice({ text: text, failed: root.noticeError, settled: true,
      dwellMs: NotificationTimeout.readingMs({
        title: text, importance: root.noticeError ? "error" : "normal"
      }) })
  }

  function _keyReleased(event) {
    if (root._dragActive && event.key === Qt.Key_Control)
      root._dragCopyMode = false
  }

  function _keyPressed(event) {
    if (root._dragActive && event.key === Qt.Key_Control) {
      event.accepted = true
      root._dragCopyMode = true
      return
    }
    if (event.key === Qt.Key_Escape) {
      event.accepted = true
      if (root.closePrompt !== null) {
        root._dismissClosePrompt()
        return
      }
      if (root.printDialog?.opened === true) {
        root.printDialog.close()
        return
      }
      if (archiveDialog.opened) {
        archiveDialog.close()
        return
      }
      if (shredDialog.opened) {
        shredDialog.close()
        return
      }
      if (mountPointDialog.opened) {
        mountPointDialog.close()
        return
      }
      if (root.diagnosticsOpen) {
        root._closeDiagnostics()
        return
      }
      if (root.settingsOpen) {
        root._closeSettings()
        return
      }
      if (root.bookmarkEditOpen) {
        root._closeBookmarkEditor()
        return
      }
      if (root.networkDialogOpen) {
        root._closeNetworkDialog()
        return
      }
      if (root.promptOpen) {
        root._closePrompt()
        return
      }
      if (root.renamingPath !== "") {
        root._cancelRename()
        return
      }
      if (root.menuOpen) {
        root._closeMenus()
        return
      }
      if (root.pathEditing) {
        root._closePathEditor()
        return
      }
      if (root.splitSearchOpen && root.splitFocused) {
        root._closeSplitSearch(true)
        return
      }
      if (root.searchOpen) {
        root._closeSearch(true)
        return
      }
      if (root.focusSelectedCount > 0) {
        if (root.splitFocused) root._clearSplitSelection()
        else root._clearSelection()
        return
      }
      // Escape dismisses transient UI, never the file manager window itself.
      return
    }
    // The inline editor owns the keyboard while it is open. Return commits
    // there; letting it bubble opened the path the rename was about to
    // replace and reported a missing file even though the rename succeeded.
    if (root.renamingPath !== "") return
    if (root.displayPromptOpen) return
    if (root.networkDialogOpen) return
    if (archiveDialog.opened) return
    if (shredDialog.opened || mountPointDialog.opened) return
    if (openWithPicker.opened) return
    if (root.printDialog?.visible === true) return
    if (root.bulkRename?.opened === true) return
    if (root.menuOpen) return
    // Key_Menu and Shift+F10 are the two spellings of "open the context menu
    // for this entry" on a keyboard.
    if (event.key === Qt.Key_Menu
        || (event.key === Qt.Key_F10 && (event.modifiers & Qt.ShiftModifier) !== 0)) {
      if (root._openKeyboardMenu()) event.accepted = true
      return
    }
    // Ctrl+, toggles Settings, so the same shortcut that opens the card can
    // dismiss it again.
    if ((event.modifiers & Qt.ControlModifier) !== 0 && event.key === Qt.Key_Comma) {
      event.accepted = true
      if (root.settingsOpen) root._closeSettings()
      else root._openSettings()
      return
    }
    if (root.settingsOpen) return
    const ctrl = (event.modifiers & Qt.ControlModifier) !== 0
    const shift = (event.modifiers & Qt.ShiftModifier) !== 0
    const alt = (event.modifiers & Qt.AltModifier) !== 0
    // Ctrl+P prints directly with the default printer and settings; the
    // dialog stays on Ctrl+Shift+P. Both use the row menu's selection pass, so
    // a key cannot offer a job the menu would refuse.
    if (ctrl && !alt && event.key === Qt.Key_P) {
      if (root._printFocusedSelection(shift)) event.accepted = true
      return
    }
    if (alt && shift && event.key === Qt.Key_F4) {
      event.accepted = true
      root._openTerminal(root.focusDir)
      return
    }
    if (ctrl && event.key === Qt.Key_L) {
      event.accepted = true
      root._openPathEditor(root.splitFocused ? "split" : "main")
      return
    }
    if (ctrl && shift && event.key === Qt.Key_F) {
      event.accepted = true
      root._toggleSearch("filter")
      return
    }
    if (ctrl && event.key === Qt.Key_F) {
      event.accepted = true
      root._toggleSearch("search")
      return
    }
    if (ctrl && event.key === Qt.Key_E) {
      event.accepted = true
      root._toggleSidebar()
      return
    }
    if (ctrl && event.key === Qt.Key_H) {
      event.accepted = true
      root._toggleHidden()
      return
    }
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
    if (ctrl && event.key === Qt.Key_R) {
      event.accepted = true
      root._refreshFocusedPane()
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
    if (pathField.focused || searchField.focused
        || splitPathField.focused || splitSearchField.focused) return
    if (ctrl && event.key === Qt.Key_A) {
      event.accepted = true
      root._selectAll()
      return
    }
    if (ctrl && event.key === Qt.Key_C) {
      event.accepted = true
      if (shift) root._copyPath()
      else root._copySelection(false)
      return
    }
    if (ctrl && shift && event.key === Qt.Key_N) {
      event.accepted = true
      root._newFolder()
      return
    }
    if (ctrl && shift && event.key === Qt.Key_T) {
      event.accepted = true
      root._openTrash(true)
      return
    }
    if (ctrl && (event.modifiers & Qt.AltModifier) !== 0 && event.key === Qt.Key_T) {
      event.accepted = true
      root._openTerminal(root.focusDir)
      return
    }
    if (ctrl && event.key === Qt.Key_X) {
      event.accepted = true
      root._copySelection(true)
      return
    }
    if (ctrl && event.key === Qt.Key_V) {
      event.accepted = true
      root._paste()
      return
    }
    if (event.key === Qt.Key_Delete || (ctrl && event.key === Qt.Key_D)) {
      event.accepted = true
      if (root.trashOpen || shift || root.rootBrowseActive) root._confirmDelete()
      else root._trashSelection()
      return
    }
    if (event.key === Qt.Key_F2) {
      event.accepted = true
      // One shortcut, three scopes: nothing selected renames the active
      // pane's folder, one entry keeps the inline editor, several homogeneous
      // entries are a batch. A mixed selection has no single rename scope, so
      // it stays refused. Eligibility is the entry point's own check, so the
      // location, permission and confinement rules still apply.
      const pane = root.splitFocused ? "split" : "main"
      if (root.focusSelectedCount > 1) {
        if (root._bulkRenameAllowed(pane, true)) root._bulkRenameOpen(pane)
        return
      }
      if (root.focusSelectedCount === 0) {
        if (root._bulkRenameAllowed(pane, false)) root._bulkRenameOpen(pane)
        return
      }
      root._renameSelection()
      return
    }
    if (event.key === Qt.Key_F5) {
      event.accepted = true
      root._refreshFocusedPane()
      return
    }
    if (ctrl && event.key === Qt.Key_T && !shift) {
      event.accepted = true
      if (root.splitFocused) root._newSplitTab(root.splitDir, true)
      else root._newTab(root.trashOpen ? "trash:" : root.dir, true)
      return
    }
    if (ctrl && event.key === Qt.Key_N && !shift) {
      event.accepted = true
      root.controller.app.newWindow(root.trashOpen ? "trash:" : root.dir, true)
      return
    }
    if (ctrl && event.key === Qt.Key_W) {
      event.accepted = true
      if (root.splitFocused) root._closeSplitTab(root.activeSplitTabId)
      else root._closeTab(root.activeTabId)
      return
    }
    if (ctrl && event.key === Qt.Key_Tab) {
      event.accepted = true
      if (root.splitFocused) root._cycleSplitTab(shift ? -1 : 1)
      else root._cycleTab(shift ? -1 : 1)
      return
    }
    const tabNumber = event.key === Qt.Key_0 ? 10
      : event.key >= Qt.Key_1 && event.key <= Qt.Key_9 ? event.key - Qt.Key_1 + 1 : 0
    if (alt && !ctrl && !shift && tabNumber > 0) {
      event.accepted = true
      root._activateTabNumber(tabNumber)
      return
    }
    if (alt && !ctrl && !shift && event.key === Qt.Key_Home) {
      if (!root.modalActive) {
        event.accepted = true
        root._goHome()
      }
      return
    } else if (root._isNumpadHome(event)) {
      event.accepted = true
      root._goHome()
    } else if (event.key === Qt.Key_Home) {
      event.accepted = true
      root._scrollFocusedView(false)
    } else if (event.key === Qt.Key_End) {
      event.accepted = true
      root._scrollFocusedView(true)
    } else if (event.key === Qt.Key_PageUp) {
      event.accepted = true
      root._scrollFocusedPage(-1)
    } else if (event.key === Qt.Key_PageDown) {
      event.accepted = true
      root._scrollFocusedPage(1)
    } else if (event.key === Qt.Key_Down) {
      event.accepted = true
      root._step(1, event.modifiers)
    } else if (event.key === Qt.Key_Up) {
      event.accepted = true
      root._step(-1, event.modifiers)
    } else if (event.key === Qt.Key_Left && (event.modifiers & Qt.AltModifier)) {
      event.accepted = true
      root._goBack()
    } else if (event.key === Qt.Key_Right && (event.modifiers & Qt.AltModifier)) {
      event.accepted = true
      root._goForward()
    } else if (event.key === Qt.Key_Left
        && (root.focusViewMode === "icons" || root.focusViewMode === "list"
          || root._paneTreeActive(root.splitFocused))) {
      event.accepted = true
      root._horizontalStep(-1, event.modifiers)
    } else if (event.key === Qt.Key_Right
        && (root.focusViewMode === "icons" || root.focusViewMode === "list"
          || root._paneTreeActive(root.splitFocused))) {
      event.accepted = true
      root._horizontalStep(1, event.modifiers)
    } else if (event.key === Qt.Key_Space) {
      event.accepted = true
      if (root.splitFocused) {
        if (root.focusSelectedRow !== null) root._activateSplitRow(root.focusSelectedRow)
      } else if (root.selectedRow !== null) root._activateRow(root.selectedRow)
    } else if (alt && (event.key === Qt.Key_Return || event.key === Qt.Key_Enter)) {
      event.accepted = true
      root._propertiesForFocused()
    } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
      event.accepted = true
      root._openSelected()
    } else if (event.key === Qt.Key_Backspace) {
      event.accepted = true
      root._goUp()
    }
  }

  // ----------------------------------------------------------------- preview

  property var mediaRows: []
  property int _mediaGen: 0
  // Probed rows keyed by _mediaKey (path + mtime + size). A hit paints
  // in the same turn as the rest of the preview; a miss probes at once
  // (the previous selection's probe is superseded by replaceKey, so no
  // debounce is needed to keep scrolling cheap).
  property var _mediaCache: new Map()

  // The selection path can change before the new pane's rows are available.
  // Probe once the selected entry resolves and again if that file changes.
  readonly property var _mediaEntry: {
    if (root.prefs.preview !== true || root.trashOpen) return null
    const row = root.focusSelectedRow
    if (row === null || root._isRemoteUri(row.path)) return null
    return row
  }
  readonly property string _mediaPath: root._mediaEntry && !root._mediaEntry.isDir
    ? String(root._mediaEntry.path ?? "") : ""
  readonly property string _mediaKey: root._mediaPath === "" ? ""
    : root._mediaPath + "\u0000" + root._mediaEntry.modified + "\u0000" + root._mediaEntry.size
  on_MediaKeyChanged: root._refreshPreview()

  function _refreshPreview() {
    ++root._mediaGen
    const key = root._mediaKey
    const cached = key !== "" ? root._mediaCache.get(key) : undefined
    root.mediaRows = cached ?? []
    if (cached === undefined && root._mediaPath !== ""
        && FileManagerBackend.ready)
      root._loadMediaInfo()
    else if (cached !== undefined)
      root._prefetchMediaNeighbours()
  }

  function _cacheMediaRows(key, rows) {
    if (key === "") return
    const cache = root._mediaCache
    cache.set(key, rows)
    // Bounded: drop the oldest entries past the cap.
    while (cache.size > 64)
      cache.delete(cache.keys().next().value)
  }

  // Warm the cache for the files the user is about to step to, so
  // sequential navigation paints media rows in the same turn. Each
  // direction supersedes its own previous prefetch.
  function _prefetchMediaNeighbours() {
    const row = root._mediaEntry
    if (row === null || row === undefined) return
    const split = root.splitFocused
    const rows = split ? root.splitRows : root.rows
    let index = -1
    for (let i = 0; i < rows.length; i++) {
      if (rows[i].path === row.path) { index = i; break }
    }
    if (index < 0) return
    const probe = (candidate, replaceKey) => {
      if (!candidate || candidate.isDir === true || candidate.broken === true) return
      const path = String(candidate.path ?? "")
      if (path === "" || root._isRemoteUri(path)) return
      const key = path + "\u0000" + candidate.modified + "\u0000" + candidate.size
      if (root._mediaCache.has(key)) return
      root._request("mediaInfo", { path: path, replaceKey: replaceKey }, result => {
        root._cacheMediaRows(key, root._mediaRowsFromInfo(result.media))
      }, () => {})
    }
    probe(rows[index + 1], "previewPrefetchNext")
    probe(rows[index - 1], "previewPrefetchPrev")
  }

  function _formatMediaDuration(ms) {
    const total = Math.max(0, Math.round((Number(ms) || 0) / 1000))
    if (total <= 0) return ""
    const h = Math.floor(total / 3600)
    const m = Math.floor((total % 3600) / 60)
    const s = total % 60
    return h > 0 ? h + ":" + String(m).padStart(2, "0") + ":" + String(s).padStart(2, "0")
      : m + ":" + String(s).padStart(2, "0")
  }

  function _mediaRowsFromInfo(info) {
    if (info === null || typeof info !== "object") return []
    const rows = []
    const add = (icon, label, value) => {
      const text = String(value ?? "").trim()
      if (text !== "") rows.push({ icon: icon, label: label, value: text })
    }
    const rate = value => {
      const bits = Number(value) || 0
      return bits > 0 ? Math.round(bits / 1000) + " kbps" : ""
    }
    const duration = root._formatMediaDuration(info.durationMs)
    const width = Number(info.width) || 0
    const height = Number(info.height) || 0
    const video = String(info.video ?? "").trim()
    const audio = String(info.audio ?? "").trim()
    const format = String(info.format ?? "").trim()
    const container = String(info.container ?? "").trim()
    const artist = String(info.artist ?? "").trim()
    const title = String(info.title ?? "").trim()
    const album = String(info.album ?? "").trim()
    const year = String(info.year ?? "").trim()
    const description = String(info.description ?? "").trim()
    let kind = String(info.kind ?? "").trim()
    if (kind !== "audio" && kind !== "video" && kind !== "image")
      kind = video !== "" ? "video" : audio !== "" ? "audio"
        : (duration === "" ? "image" : "video")

    const tag = key => String(info[key] ?? "").trim()
    // Common tags first, for audio and video alike; empty ones never
    // reach the pane.
    add("music", "Artist", artist)
    add("music", "Album artist", tag("albumArtist"))
    if (kind === "audio")
      add("text", "Track name", title)
    else if (kind === "video")
      add("text", "Title", title)
    add("music", "Album", album)
    add("music", "Composer", tag("composer"))
    add("music", "Genre", tag("genre"))
    add("text", "Track", tag("track"))
    add("music-album", "Disc", tag("disc"))
    add("info", "Year", year)
    add("text", "Description", description)
    add("text", "Comment", tag("comment"))
    add("info", "Copyright", tag("copyright"))
    add("info", "Encoder", tag("encoder"))

    if (kind === "audio") {
      add("clock", "Duration", duration)
      if (audio !== "") {
        const parts = [audio]
        const channels = Number(info.channels) || 0
        const layout = tag("channelLayout")
        if (channels > 0) parts.push(channels + (channels === 1 ? " channel" : " channels"))
        if (layout !== "") parts.push(layout)
        const sampleRate = Number(info.sampleRate) || 0
        if (sampleRate > 0) parts.push((Math.round(sampleRate / 100) / 10) + " kHz")
        const bitDepth = Number(info.audioBitDepth) || 0
        if (bitDepth > 0) parts.push(bitDepth + "-bit")
        const bitRate = rate(info.bitRate)
        if (bitRate !== "") parts.push(bitRate)
        add("headphones", "Audio", parts.join(" • "))
      }
    } else if (kind === "video") {
      add("clock", "Duration", duration)
      add("clapperboard", "Codec", video)
      add("gauge", "Profile", tag("codecProfile"))
      if (width > 0 && height > 0)
        add("frame", "Resolution", Math.round(width) + " x " + Math.round(height))
      const frameRate = Number(info.frameRate) || 0
      if (frameRate > 0) {
        const whole = Math.round(frameRate)
        add("clock", "Frame rate",
          Math.abs(frameRate - whole) < 0.01 ? whole + " fps"
            : Number(frameRate.toFixed(3)) + " fps")
      }
      const bitDepth = Number(info.videoBitDepth) || 0
      if (bitDepth > 0) add("gauge", "Bit depth", bitDepth + "-bit")
      add("monitor", "Scan type", tag("scanType"))
      const hdr = [tag("hdrFormat"), tag("colorPrimaries"), tag("colorTransfer")]
        .filter(part => part !== "")
      if (hdr.length > 0) add("sun", "HDR", hdr.join(" · "))
      add("gauge", "Bitrate", rate(info.bitRate))
      add("clapperboard", "Container type", container)
      add("gauge", "Stream bandwidth", rate(info.streamBitRate))
    } else {
      // Only still images show dimensions. Audio cover art is classified as
      // audio above, so its artwork width cannot leak in as Resolution.
      add("file", "Format", format)
      if (width > 0 && height > 0)
        add("frame", "Resolution", Math.round(width) + " x " + Math.round(height))
      const bitDepth = Number(info.imageBitDepth) || 0
      if (bitDepth > 0) add("gauge", "Bit depth", bitDepth + "-bit")
      add("image", "Color space", tag("colorSpace"))
    }
    return rows
  }

  function _loadMediaInfo() {
    const path = root._mediaPath
    if (path === "" || !FileManagerBackend.ready) return
    const key = root._mediaKey
    const generation = ++root._mediaGen
    root._request("mediaInfo", { path: path, replaceKey: "preview" }, result => {
      const rows = root._mediaRowsFromInfo(result.media)
      root._cacheMediaRows(key, rows)
      if (generation !== root._mediaGen) return
      root.mediaRows = rows
      root._prefetchMediaNeighbours()
    }, error => {
      if (generation === root._mediaGen) root.mediaRows = []
    })
  }

  // ------------------------------------------------------------------ timers

  property PropertyAnimation viewScrollAnimation: PropertyAnimation {
    duration: Ui.fastMs
    easing.type: Easing.OutCubic
    property: "contentY"
  }

  // Preference persistence only. The visual step has already been applied by
  // the time this fires; a longer window coalesces a burst into one write.
  property Timer zoomCommitTimer: Timer {
    interval: 180
    repeat: false
    onTriggered: root._flushZoom()
  }

  property Timer dragTabTimer: Timer {
    id: dragTabTimer
    interval: 300
    onTriggered: root._openDragTab()
  }

  property Timer reloadTimer: Timer {
    id: reloadTimer
    property int generation: -1
    interval: 140
    onTriggered: if (!root.trashOpen && generation === root._loadGen)
      root._loadDir(false, true)
  }

  property Timer _treePrefetchTimer: Timer {
    id: treePrefetchTimer
    interval: 120
    repeat: false
    onTriggered: root._runTreePrefetch()
  }
  property Timer _treeOpenTimer: Timer {
    id: treeOpenTimer
    interval: Ui.fastMs + 20
    repeat: false
    onTriggered: {
      root._treeOpening = false
      root._treeOpeningPath = ""
      root._treeOpenFade = false
    }
  }
  property Timer _splitTreeOpenTimer: Timer {
    id: splitTreeOpenTimer
    interval: Ui.fastMs + 20
    repeat: false
    onTriggered: {
      root._splitTreeOpening = false
      root._splitTreeOpeningPath = ""
      root._splitTreeOpenFade = false
    }
  }
  property Timer _treeCloseTimer: Timer {
    id: treeCloseTimer
    interval: Ui.fastMs + 80
    repeat: false
    onTriggered: root._finishTreeClose(false)
  }
  property Timer _splitTreeCloseTimer: Timer {
    id: splitTreeCloseTimer
    interval: Ui.fastMs + 80
    repeat: false
    onTriggered: root._finishTreeClose(true)
  }
  property Timer _treeModeTimer: Timer {
    id: treeModeTimer
    interval: Ui.fastMs + 80
    repeat: false
    onTriggered: root._finishTreeModeClose(false)
  }
  property Timer _splitTreeModeTimer: Timer {
    id: splitTreeModeTimer
    interval: Ui.fastMs + 80
    repeat: false
    onTriggered: root._finishTreeModeClose(true)
  }
  property Timer splitReloadTimer: Timer {
    id: splitReloadTimer
    property int generation: -1
    interval: 140
    onTriggered: if (root.splitOpen && generation === root._splitGen)
      root._loadSplitDir(root.splitDir, false, undefined, true)
  }

  property Timer devicesRefreshTimer: Timer {
    id: devicesRefreshTimer
    interval: 150
    onTriggered: if (!root.operationBusy) root._loadPlaces()
  }

  // GVfs announces mounts and removals; the slow poll is only a fallback for
  // hotplug events the volume monitor does not see.
  property Timer devicesTimer: Timer {
    id: devicesTimer
    interval: 3000
    repeat: true
    running: true
    onTriggered: {
      if (root.operationBusy) return
      root._loadPlaces(true)
      root._loadNetworks(true)
    }
  }

  // Rotating address hints. The two-second beat is scheduling, not animation:
  // the field's own SlideSwap paints the change on the motion policy's clock,
  // so the timer never synchronizes any geometry. It runs only while the
  // empty address field is actually on screen; typing pauses it without
  // touching the user's text, and reduced motion leaves the first example.
  property Timer networkExampleTimer: Timer {
    id: networkExampleTimer
    interval: 2000
    repeat: true
    running: root.networkDialogOpen && MotionPolicy.enabled
      && root.networkDialogReveal > 0.99
      && root.networkDialogMode !== "auth"
      && String(root.networkDraftUri ?? "") === ""
      && (root.window?.visible ?? true)
    onTriggered: root._networkExampleIndex =
      (root._networkExampleIndex + 1) % NetworkProtocols.examples().length
  }

  property Timer bookmarkSettleTimer: Timer {
    id: bookmarkSettleTimer
    interval: Ui.normalMs + 80
    onTriggered: root._bookmarkNewPath = ""
  }

  property Timer bookmarkRemoveTimer: Timer {
    id: bookmarkRemoveTimer
    interval: Ui.normalMs
    onTriggered: {
      const path = root._bookmarkRemovePath
      root._bookmarkRemovePath = ""
      if (path !== "") root.bookmarksStore.removeBookmark(path)
    }
  }

  property Timer deviceHideTimer: Timer {
    id: deviceHideTimer
    interval: Ui.normalMs
    onTriggered: {
      root._setShowHiddenDrives(false)
      root._deviceRemoveKeys = ({})
    }
  }

  property Timer deviceRevealTimer: Timer {
    id: deviceRevealTimer
    interval: Ui.normalMs
    onTriggered: root._deviceRevealKeys = ({})
  }

  // A short settle keeps a burst of keystrokes from starting one walk per
  // character while still making the first result feel attached to the last
  // key. Superseded requests are cancelled by replaceKey, so the debounce is
  // only there to avoid pointless worker churn.
  property Timer searchTimer: Timer {
    id: searchTimer
    interval: 90
    onTriggered: root._runSearch()
  }

  property Timer splitSearchTimer: Timer {
    id: splitSearchTimer
    interval: 90
    onTriggered: root._runSearch("split")
  }

  property Timer selectionInfoTimer: Timer {
    id: selectionInfoTimer
    interval: 140
    onTriggered: {
      const path = root._selectionInfoPath
      const key = root._selectionInfoKey
      if (path === "") return
      const gen = ++root._selectionInfoGen
      // The status bar is the one place that shows an exact folder count, so
      // this request asks for it explicitly. Navigation and the rest of the
      // selection metadata stay free of a full-directory scan.
      const args = { path: path, replaceKey: "selection", countChildren: true }
      if (key !== "") args.pathKey = key
      root._request("stat", args, result => {
          if (gen !== root._selectionInfoGen) return
          if (root.focusSelectedRows.length !== 1) return
          if (key !== "" && root.focusSelectedKey !== key) return
          if (key === "" && root.focusSelectedPath !== path) return
          root._selectionChildCount = Number(result.childCount) || 0
        }, function() {})
    }
  }

  property Timer recentMountTimer: Timer {
    id: recentMountTimer
    interval: 900
    onTriggered: root._recentMountDevice = ""
  }

  // ------------------------------------------------------------------- window

  property Component _standalone: Component {
    id: standalone

    FileManagerSurface {
      presented: root.controller.app.visible
      title: root.windowTitle
      onCloseRequested: root._requestClose()
    }
  }

  property Connections _paneMotion: Connections {
    target: root.window

    // The window has painted the widths it was created with, so animating
    // them from here on is a user toggle, not a boot artifact.
    function onFrameSwapped() {
      if (!root._paneMotionReady) root._paneMotionReady = true
    }
  }

  property Connections _windowActivity: Connections {
    target: root.window

    function onActiveChanged() {
      if (!root.window || !root.window.active || !root._shownBefore) return
      if (root.modalActive || root.renamingPath !== "" || root.pathEditing
          || root.closePrompt !== null) return
      if (!root.trashOpen && root.dir !== "")
        root._loadDir(false, true)
      if (root.splitOpen && root.splitDir !== "")
        root._loadSplitDir(root.splitDir, false, undefined, true)
    }
  }

  property Connections _windowVisibility: Connections {
    target: root.window

    function onVisibleChanged() {
      if (root.window.visible) {
        if (root._shownBefore) {
          if (root._placesLoaded) root._loadPlaces()
          root._loadNetworks()
          if (root.dir !== "") root._reload()
        }
        root._shownBefore = true
        Qt.callLater(root._focusView)
      } else {
        root._closeMenus()
        root.closePrompt = null
        root._closePromptFocus = null
        root._closePrompt()
        archiveDialog.close()
        shredDialog.close()
        mountPointDialog.close(true)
        openWithPicker.close()
        root.pathEditing = false
        reloadTimer.stop()
        searchTimer.stop()
        root._dropTextNotices()
        root.notice = ""
        root._rubberActive = false
      }
    }
  }

  property Item surfaceContent:
    Item {
      id: content

      parent: root.window?.contentItem ?? null
      anchors.fill: parent
      opacity: root.controller?.contentOpacity ?? 1
      focus: true

      function scrollCrumbs() {
        Qt.callLater(function() {
          crumbFlick.contentX = Math.max(0, crumbFlick.contentWidth - crumbFlick.width)
        })
      }

      Shortcut {
        sequence: "Ctrl+Z"
        context: Qt.WindowShortcut
        enabled: root.historyShortcutAvailable
        onActivated: root._undo()
      }

      Shortcut {
        sequence: "Ctrl+Shift+Z"
        context: Qt.WindowShortcut
        enabled: root.historyShortcutAvailable
        onActivated: root._redo()
      }

      Item {
        id: externalFileDrag
        Drag.dragType: Drag.Automatic
        Drag.supportedActions: Qt.CopyAction
        Drag.proposedAction: Qt.CopyAction
        // The visual preview's lifetime is the native drag's: drop,
        // cancel and source destruction all pass through this edge.
        Drag.onActiveChanged: {
          if (!Drag.active) {
            root._externalDragActive = false
            FileDragPreview.end(root._windowKey)
          }
        }
      }

      // Native drops from other applications and from sibling File
      // Manager windows. The data transfer is Qt's; this area only
      // resolves the destination and runs the same conflict-checked
      // transfer a pane drop uses. Motion over any window keeps the
      // shared preview card on the pointer.
      DropArea {
        anchors.fill: parent
        keys: ["text/uri-list"]
        enabled: !root.modalActive && !root.trashOpen
        // While the drag is over any FM window this DropArea is the
        // card's only publisher (see FileDragPreview.dropHover).
        onEntered: FileDragPreview.dropEnter()
        onExited: FileDragPreview.dropLeave()
        onPositionChanged: (drag) => {
          const globalAt = mapToGlobal(drag.x, drag.y)
          FileDragPreview.move(FileDragPreview.token, globalAt.x, globalAt.y)
        }
        onDropped: (drag) => {
          FileDragPreview.dropLeave()
          if (root._dropExternalUrls(drag.urls, drag.x, drag.y, drag.modifiers))
            drag.accept()
        }
      }

      Keys.onPressed: (event) => root._keyPressed(event)
      Keys.onReleased: (event) => root._keyReleased(event)

      component PaneTabBar: Rectangle {
        id: paneTabs
        property string namePrefix: "fileManagerTab"
        property var tabRows: []
        property string currentId: ""
        property bool focused: false
        property string pane: "main"
        property string dropTabId: ""
        property string enteringTabId: ""
        property real enterProgress: 1
        property real closingWidth: 0
        property real closingProgress: 0
        property int _knownTabCount: 0

        // The width a chip occupies right now. Creation grows the new chip
        // from zero while the others give up the space; closure holds the
        // removed chip's width as a reserve that collapses. Both cases keep
        // the chips contiguous and inside the pane for every intermediate
        // value, including when the pane width changes mid-transition.
        function tabWidthFor(id) {
          const strip = paneTabList.width
          const count = paneTabs.tabRows.length
          if (count <= 0) return 0
          const reserve = paneTabs.closingWidth * paneTabs.closingProgress
          const available = Math.max(0, strip - reserve)
          if (paneTabs.enteringTabId === "" && reserve <= 0.01)
            return paneTabList.restingTabWidth
          const share = available / count
          if (paneTabs.enteringTabId !== "") {
            const grown = share * Math.max(0, Math.min(1, paneTabs.enterProgress))
            if (String(id) === paneTabs.enteringTabId) return grown
            return Math.max(0, (available - grown) / Math.max(1, count - 1))
          }
          return share
        }

        // Chips are placed by their own bindings rather than by a positioner:
        // Row and ListView lay children out on a later polish pass, which is
        // exactly the one frame in which a chip's x could still trail the
        // width it just took. Summing the live widths in order keeps every
        // chip contiguous on the frame its width changes.
        function tabOffsetFor(index) {
          let offset = 0
          const rows = paneTabs.tabRows
          for (let i = 0; i < index && i < rows.length; i++)
            offset += paneTabs.tabWidthFor(rows[i]?.id ?? "")
          return offset
        }

        function tabRowWidth() {
          return paneTabs.tabOffsetFor(paneTabs.tabRows.length)
        }

        function _startEntering(id) {
          paneTabs.closingWidth = 0
          paneTabs.closingProgress = 0
          paneTabs.enteringTabId = id
          if (id === "" || !MotionPolicy.enabled) {
            paneTabs.enterProgress = 1
            paneTabs.enteringTabId = ""
            return
          }
          paneTabs.enterProgress = 0
          enterAnim.restart()
        }

        function _startClosing(removedWidth, remaining) {
          paneTabs.enteringTabId = ""
          paneTabs.enterProgress = 1
          if (remaining <= 1 || !MotionPolicy.enabled) {
            paneTabs.closingWidth = 0
            paneTabs.closingProgress = 0
            return
          }
          paneTabs.closingWidth = Math.max(0, removedWidth)
          paneTabs.closingProgress = 1
          closeAnim.restart()
        }

        onTabRowsChanged: {
          const count = paneTabs.tabRows.length
          const previous = paneTabs._knownTabCount
          paneTabs._knownTabCount = count
          if (count > previous && previous > 0) {
            const id = String(paneTabs.tabRows[count - 1]?.id ?? "")
            paneTabs._startEntering(id)
            return
          }
          if (count < previous) {
            const removedWidth = paneTabs.closingWidth > 0
              ? paneTabs.closingWidth : paneTabList.width / Math.max(1, previous)
            paneTabs._startClosing(removedWidth, count)
            return
          }
          if (count <= 1) {
            paneTabs.enteringTabId = ""
            paneTabs.enterProgress = 1
            paneTabs.closingWidth = 0
            paneTabs.closingProgress = 0
          }
        }

        NumberAnimation {
          id: enterAnim
          target: paneTabs
          property: "enterProgress"
          from: 0
          to: 1
          duration: MotionPolicy.duration(Ui.fastMs)
          easing.type: Easing.OutCubic
          onFinished: if (paneTabs.enteringTabId !== "") paneTabs.enteringTabId = ""
        }

        NumberAnimation {
          id: closeAnim
          target: paneTabs
          property: "closingProgress"
          from: 1
          to: 0
          duration: MotionPolicy.duration(Ui.fastMs)
          easing.type: Easing.OutCubic
          onFinished: {
            paneTabs.closingWidth = 0
            paneTabs.closingProgress = 0
          }
        }
        signal activated(string id)
        signal closed(string id)
        signal added()
        objectName: paneTabs.namePrefix + "s"
        clip: true
        color: Ui.solid("background_1")
        TapHandler { onTapped: root._focusView() }

        function tabAtContentPoint(sceneX, sceneY) {
          const p = paneTabList.mapFromItem(content, sceneX, sceneY)
          if (p.x < 0 || p.y < 0 || p.x >= paneTabList.width || p.y >= paneTabList.height)
            return null
          // The live delegate owns the hit region: widths differ while a tab
          // is growing in, so a uniform division would miss the chip.
          const child = paneTabRow.childAt(p.x + paneTabList.contentX, p.y)
          const index = child === null ? -1 : Number(child.index ?? -1)
          if (index < 0 || index >= paneTabs.tabRows.length) return null
          const tab = paneTabs.tabRows[index]
          return { pane: paneTabs.pane, id: String(tab.id ?? ""),
            dir: String(tab.dir ?? ""), index: index,
            current: String(tab.id ?? "") === paneTabs.currentId,
            trash: tab.trashOpen === true }
        }

        Flickable {
          id: paneTabList

          anchors.left: parent.left
          anchors.right: paneAddTab.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          clip: true
          interactive: contentWidth > width
          boundsBehavior: Flickable.StopAtBounds
          contentWidth: paneTabRow.width
          contentHeight: height

          // The resting share keeps the minimum readable chip width; every
          // intermediate value comes from tabWidthFor above.
          readonly property real restingTabWidth: paneTabs.tabRows.length <= 1
            ? Math.max(0, width) : Math.max(96, width / paneTabs.tabRows.length)

          // One shared progress per structural change, with every chip's
          // width derived from it. The Row lays the chips out from those live
          // widths in the same frame, so a chip's position can never trail a
          // width the way a delegate view's layout does for one frame. That
          // also keeps a strip which is being resized (split view opening)
          // attached to the current pane width on every frame.

          Item {
            id: paneTabRow
            width: paneTabs.tabRowWidth()
            height: paneTabList.height

            Repeater {
              model: paneTabs.tabRows.length
              delegate: Rectangle {
                id: paneTabChip
                objectName: paneTabs.namePrefix + "Chip"
                required property int index
                readonly property var tabData: paneTabs.tabRows[index] ?? ({})
                readonly property bool current: tabData.id === paneTabs.currentId
                readonly property bool dropTarget: paneTabs.dropTabId !== ""
                  && tabData.id === paneTabs.dropTabId
                readonly property bool rootTab: String(tabData.rootPath ?? "") !== ""
                readonly property string title: root._tabTitle(tabData)

                x: paneTabs.tabOffsetFor(index)
                width: paneTabs.tabWidthFor(tabData.id)
                height: paneTabList.height
                radius: 0
                // Elevation is marked by the folder glyph itself, not by filling
                // the whole chip: a red icon stays legible in focused and
                // background tabs without making the strip look like an alert.
                // Activation is logical immediately; only the elevation
                // fades, so a switch reads as a handover instead of a snap.
                // A Behavior retargets from the current frame, which keeps
                // rapid tab switching (and motion off) correct.
                color: paneTabChip.dropTarget ? Ui.tint("yellow", 0.24)
                  : paneTabChip.current ? Ui.tint("foreground_1", 0.1)
                  : tabHover.hovered ? Ui.tint("foreground_1", 0.045) : "transparent"
                Behavior on color {
                  enabled: MotionPolicy.enabled
                  ColorAnim {}
                }
                border.width: paneTabChip.dropTarget ? 0 : 1
                border.color: paneTabChip.dropTarget ? Ui.tint("yellow", 0.7)
                  : paneTabChip.current ? Ui.tint("foreground_1", 0.16)
                  : Ui.tint("foreground_1", 0.06)
                Behavior on border.color {
                  enabled: MotionPolicy.enabled
                  ColorAnim {}
                }
                HoverHandler { id: tabHover }

                Icon {
                  anchors.left: parent.left
                  anchors.leftMargin: 10
                  anchors.verticalCenter: parent.verticalCenter
                  size: 14
                  name: paneTabChip.tabData.trashOpen === true ? "trash" : "file-folder"
                  colorKey: paneTabChip.rootTab ? "red"
                    : paneTabChip.current ? "accent" : "foreground_1"
                }
                Text {
                  anchors.left: parent.left
                  anchors.leftMargin: 30
                  anchors.right: parent.right
                  anchors.rightMargin: 32
                  anchors.verticalCenter: parent.verticalCenter
                  objectName: paneTabs.namePrefix + "Title"
                  text: paneTabChip.title
                  color: paneTabChip.current ? Ui.solid("foreground_0")
                    : Ui.tint("foreground_1", 0.78)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontS + 1
                  elide: Text.ElideMiddle
                  textFormat: Text.PlainText
                }
                MouseArea {
                  id: paneTabMouse
                  anchors.fill: parent
                  enabled: !root.modalActive
                  hoverEnabled: !root.modalActive
                  acceptedButtons: Qt.LeftButton | Qt.MiddleButton
                  cursorShape: Qt.ArrowCursor
                  onClicked: (mouse) => {
                    if (mouse.button === Qt.MiddleButton)
                      paneTabs.closed(paneTabChip.tabData.id)
                    else
                      paneTabs.activated(paneTabChip.tabData.id)
                  }
                }
                IconButton {
                  anchors.right: parent.right
                  anchors.rightMargin: 4
                  anchors.verticalCenter: parent.verticalCenter
                  objectName: paneTabs.namePrefix + "Close"
                  name: "xmark"
                  hoverColorKey: "red"
                  animationsEnabled: MotionPolicy.enabled
                  slotSize: 24
                  iconSize: 12
                  flat: true
                  takesFocus: false
                  onClicked: paneTabs.closed(paneTabChip.tabData.id)
                }
              }
            }
          }
        }

        IconButton {
          id: paneAddTab
          objectName: paneTabs.namePrefix + "Add"
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          height: paneTabs.height
          width: height
          glyph: "+"
          slotSize: height
          iconSize: 17
          cornerRadius: 0
          flat: true
          color: paneAddTab.hovered ? Ui.solid("accent") : "transparent"
          glyphColorKey: paneAddTab.hovered ? "background_0" : "foreground_1"
          takesFocus: false
          tipText: "New tab"
          tipSide: "bottom"
          onClicked: paneTabs.added()
        }
        Divider {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
        }
        Rectangle {
          objectName: paneTabs.namePrefix + "Focus"
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: 2
          color: Ui.solid("accent")
          opacity: paneTabs.focused ? 1 : 0
          visible: opacity > 0.001
          z: 3
          Behavior on opacity {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }
      }

      // A toolbar group divider. The 30px host keeps it on the button row's
      // baseline in a plain Row, and the hairline itself is the shared Divider
      // primitive turned upright.
      component ToolbarSeparator: Item {
        width: 9
        height: 30
        property bool groupEmpty: false
        visible: !groupEmpty
        Divider {
          anchors.centerIn: parent
          width: 1
          height: 16
          color: Ui.tint("foreground_1", 0.16)
        }
      }

      component ToolbarButton: Rectangle {
        id: tool
        property string iconName: ""
        property string tip: ""
        property bool active: false
        property bool usable: true
        property bool middleClickable: false
        property bool middleUsable: tool.usable
        property bool danger: false
        // A conditional toolbar action owns its footprint, not just its
        // paint: presence collapses the button and the rhythm gap after it
        // together, so the neighbouring buttons glide with it exactly like
        // the media player's toolbar (see IconBtn.presence there).
        property bool present: true
        property real presence: tool.present ? 1 : 0
        readonly property real slotWidth: 30
        readonly property real slotGap: 3
        // The face reads hover through the root: a child binding that
        // names the later MouseArea sibling evaluates before it exists
        // and dies, leaving the face at Rectangle's default lightgray.
        readonly property bool mouseHovered: hover.containsMouse
        signal clicked()
        signal alternateClicked()
        signal middleClicked()
        width: (tool.slotWidth + tool.slotGap) * tool.presence
        height: 30
        // Transparent: the face below paints the slot; a Rectangle's
        // default fill would paint the whole footprint white.
        color: "transparent"
        visible: tool.presence > 0.001
        clip: true
        opacity: tool.presence * (tool.usable ? 1 : 0.38)
        Behavior on presence {
          enabled: MotionPolicy.enabled
          Glide { ms: Ui.normalMs }
        }
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        // The face paints only the slot; the trailing gap in the footprint
        // is transparent spacing, so the glyph sits dead center of the
        // hover/active pill and of the hit area (both are the slot).
        Rectangle {
          width: tool.slotWidth * tool.presence
          height: parent.height
          radius: RoundingPolicy.radius
          color: tool.danger && tool.mouseHovered && tool.usable
              ? Ui.tint("red", 0.16)
            : tool.active ? Ui.tint("accent", 0.2)
            : tool.mouseHovered && tool.usable ? Ui.tint("foreground_1", 0.1) : "transparent"

          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }
        }
        CrossfadeIcon {
          anchors.horizontalCenter: parent.left
          anchors.horizontalCenterOffset: tool.slotWidth * tool.presence / 2
          anchors.verticalCenter: parent.verticalCenter
          size: 16
          name: tool.iconName
          colorKey: tool.danger ? "red" : tool.active ? "accent" : "foreground_1"
          animate: MotionPolicy.enabled
        }
        MouseArea {
          id: hover
          width: tool.slotWidth * tool.presence
          height: parent.height
          hoverEnabled: true
          enabled: (tool.usable || (tool.middleClickable && tool.middleUsable))
            && tool.presence > 0.999
          acceptedButtons: Qt.LeftButton | Qt.RightButton
            | (tool.middleClickable ? Qt.MiddleButton : 0)
          cursorShape: Qt.ArrowCursor
          onClicked: (mouse) => {
            if (mouse.button === Qt.MiddleButton) {
              if (tool.middleUsable) {
                root._focusView()
                tool.middleClicked()
              }
              return
            }
            if (!tool.usable) return
            root._focusView()
            if (mouse.button === Qt.RightButton) tool.alternateClicked()
            else tool.clicked()
          }
        }
        ToolTip {
          anchorItem: tool
          text: tool.tip
          open: hover.containsMouse && tool.usable && tool.tip !== "" && !root.menuOpen
          side: "bottom"
          maxWidth: 220
        }
      }

      // The sidebar row implementation is shared with the File Picker
      // (shell/common/file/FileSidebarRow.qml); this alias only supplies
      // the File Manager's modal suppression and content item.
      component SidebarRow: FileSidebarRow {
        suppressed: root.modalActive
        hostItem: content
        tallObjectName: "fileManagerDeviceRow"
        bookmarkStarObjectName: "fileManagerBookmarkStar"
        deviceProgressObjectName: "fileManagerDeviceProgress"
        deviceUsageObjectName: "fileManagerDeviceUsageBar"
      }


      // One reorderable device section. Rows keep their uniform 36px height,
      // follow the pointer while dragging, and the other rows animate into the
      // gap. Rows are declared through the column's rowContent path, so the
      // shared engine owns the slots, the shift animation and the single
      // accent insertion line.
      component DeviceColumn: SidebarReorderColumn {
        id: deviceList
        objectName: "fileManagerDeviceColumn"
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

            SidebarRow {
              width: parent.width
              // The row owns its own animated height; overriding it here made
              // hiding a disk collapse instantly while bookmarks glided.
              rowHeight: deviceList.rowHeight
              iconName: String(deviceRow.rowData?.icon ?? "")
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
              active: deviceRow.rowData?.mounted !== false && !root.focusTrashOpen
                && root.focusDir === deviceRow.rowData?.path
              onActivated: root._activateDevice(deviceRow.rowData)
              onMiddleClicked: root._openDeviceInNewTab(deviceRow.rowData)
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

      // Bookmark rows keep the same drag-reorder and reveal vocabulary as the
      // drive lists, but they are a plain folder list, so every row is 30px.
      // The bookmark list implementation is shared with the File Picker
      // (shell/common/file/FileBookmarkColumn.qml); this alias supplies
      // the File Manager's settle state and navigation actions.
      component BookmarkColumn: FileBookmarkColumn {
        currentPath: root.focusTrashOpen ? "" : root.focusDir
        removePath: root._bookmarkRemovePath
        newPath: root._bookmarkNewPath
        rowRole: "fileManagerBookmarkRow"
        bookmarksReady: root.bookmarksStore.bookmarksReady
        hostItem: content
        suppressed: root.modalActive
        onActivated: (path) => root._openLocation(path, true)
        onMiddleClicked: (path) => root._openInNewTab(path, false)
        onContextMenu: (row, point) => root._openBookmarkMenu(row, point)
        onStarClicked: (path) => root._removeBookmarkAnimated(path)
      }


      // The row artwork itself is the shared FileRowArtwork; this alias
      // supplies the File Manager's thumbnail policy, ink opacity and
      // type-glyph mapping so the rows keep their exact public surface.
      component RowArtwork: FileRowArtwork {
        id: artwork
        property bool restricted: false
        engine: FileManagerBackend
        remoteMaxBytes: root.controller.app.remoteThumbnailBudget()
        localMaxBytes: root.controller.app.localThumbnailBudget()
        kindEnabled: root.controller.app.thumbnailsEnabled(artwork.entry.kind, artwork.viewMode)
        thumbnailsPaused: root.settingsOpen || root.thumbnailCacheBusy
        thumbnailObjectName: "fileManagerRowThumbnail"
        iconName: root._iconOf(artwork.entry)
        iconColorKey: artwork.restricted ? "red" : root._iconColorKey(artwork.entry)
        opacity: root._entryInkOpacity(artwork.entry)
      }

      // Keep delegate geometry and the view's scroll state while releasing
      // the controls, bindings, and images belonging to inactive views.
      component FileViewSlot: Loader {
        id: viewSlot
        required property int index
        required property string mode
        property bool secondary: false
        property bool pooled: false
        property int indexOffset: 0
        property var viewportOverride: null
        readonly property int displayIndex: viewSlot.index + viewSlot.indexOffset
        readonly property var paneRows: secondary ? root._splitViewModelRows : root._viewModelRows
        readonly property var entry: viewSlot.index >= 0
          ? (paneRows[viewSlot.displayIndex] ?? null) : null
        readonly property bool groupHeader: entry?.groupHeader === true
        readonly property bool collapsedPlaceholder: entry?.collapsedPlaceholder === true
        active: root._viewVisible(mode, secondary ? "split" : "main")
          && (!secondary || root.splitOpen || root.splitVisibleWidth > 0.001)
      }

      component CollapsedPlaceholderCell: Item {
        objectName: "fileManagerCollapsedPlaceholder"
      }

      component GroupAddTransition: Transition {
        enabled: root._groupAnimating
        NumberAnimation {
          property: "opacity"
          from: 0
          to: 1
          duration: Ui.fastMs
          easing.type: Easing.OutCubic
        }
        NumberAnimation {
          property: "scale"
          from: 0.985
          to: 1
          duration: Ui.fastMs
          easing.type: Easing.OutCubic
        }
      }

      component GroupRemoveTransition: Transition {
        enabled: root._groupAnimating
        NumberAnimation {
          property: "opacity"
          from: 1
          to: 0
          duration: Ui.fastMs
          easing.type: Easing.OutCubic
        }
        NumberAnimation {
          property: "scale"
          from: 1
          to: 0.985
          duration: Ui.fastMs
          easing.type: Easing.OutCubic
        }
      }

      component GroupDisplacedTransition: Transition {
        enabled: root._groupAnimating
        NumberAnimation {
          properties: "x,y"
          duration: Ui.normalMs
          easing.type: Easing.OutCubic
        }
      }

      component DetailsSlot: FileViewSlot {
        id: detailsSlot
        mode: "details"
        width: secondary ? root.splitTableWidth : root.rowWidth
        clip: true
        readonly property int baseRowHeight: secondary ? root.splitRowHeight : root.rowHeight
        readonly property bool treeMotion: secondary
          ? (root.splitTreeActive || root._splitTreeModeClosing)
          : (root.treeActive || root._treeModeClosing)
        readonly property bool treeOpening: detailsSlot.entry !== null
          && detailsSlot.entry !== undefined
          && root._treeRowOpening(detailsSlot.entry, detailsSlot.secondary)
        readonly property bool treeClosing: detailsSlot.entry !== null
          && detailsSlot.entry !== undefined
          && root._treeRowClosing(detailsSlot.entry, detailsSlot.secondary)
        readonly property bool treeOpenFade: secondary
          ? root._splitTreeOpenFade : root._treeOpenFade
        property real _treeReveal: 1
        property bool _treeCollapsed: false
        property NumberAnimation _treeRevealAnim: NumberAnimation {
          target: detailsSlot
          property: "_treeReveal"
          from: 0
          to: 1
          duration: Ui.fastMs
          easing.type: Easing.OutCubic
        }
        height: detailsSlot.collapsedPlaceholder ? 0
          : (MotionPolicy.enabled && detailsSlot.treeMotion
              && detailsSlot.treeOpening && !detailsSlot.treeOpenFade
            ? detailsSlot.baseRowHeight * detailsSlot._treeReveal
            : (MotionPolicy.enabled && detailsSlot.treeMotion
                && detailsSlot.treeClosing && detailsSlot._treeCollapsed
              ? 0 : detailsSlot.baseRowHeight))
        opacity: MotionPolicy.enabled && detailsSlot.treeMotion
          ? ((detailsSlot.treeOpening ? detailsSlot._treeReveal : 1)
            * (detailsSlot.treeClosing && detailsSlot._treeCollapsed ? 0 : 1))
          : 1
        Behavior on height {
          enabled: MotionPolicy.enabled && detailsSlot.treeMotion
            && !detailsSlot.treeOpening
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        Behavior on opacity {
          enabled: MotionPolicy.enabled && detailsSlot.treeMotion
            && !detailsSlot.treeOpening
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        function _armTreeMotion() {
          if (detailsSlot.treeOpening) {
            detailsSlot._treeRevealAnim.stop()
            detailsSlot._treeReveal = 0
            detailsSlot._treeCollapsed = false
            Qt.callLater(function() {
              if (!detailsSlot || !detailsSlot.treeOpening) return
              detailsSlot._treeRevealAnim.restart()
            })
          }
          if (detailsSlot.treeClosing) {
            detailsSlot._treeRevealAnim.stop()
            detailsSlot._treeReveal = 1
            detailsSlot._treeCollapsed = false
            Qt.callLater(function() {
              if (detailsSlot) detailsSlot._treeCollapsed = true
            })
          }
        }
        function _resetTreeMotion() {
          detailsSlot._treeRevealAnim.stop()
          detailsSlot._treeReveal = 1
          detailsSlot._treeCollapsed = false
        }
        Component.onCompleted: {
          if (detailsSlot.treeOpening || detailsSlot.treeClosing)
            detailsSlot._armTreeMotion()
          else
            detailsSlot._resetTreeMotion()
        }
        onTreeOpeningChanged: {
          if (detailsSlot.treeOpening) detailsSlot._armTreeMotion()
          else {
            detailsSlot._treeRevealAnim.stop()
            detailsSlot._treeReveal = 1
          }
        }
        onTreeClosingChanged: {
          if (detailsSlot.treeClosing) detailsSlot._armTreeMotion()
          else detailsSlot._treeCollapsed = false
        }
        onEntryChanged: {
          if (detailsSlot.treeOpening || detailsSlot.treeClosing)
            detailsSlot._armTreeMotion()
          else
            detailsSlot._resetTreeMotion()
        }
        ListView.onPooled: {
          detailsSlot.pooled = true
          detailsSlot._treeRevealAnim.stop()
        }
        ListView.onReused: {
          detailsSlot.pooled = false
          if (detailsSlot.treeOpening || detailsSlot.treeClosing)
            detailsSlot._armTreeMotion()
        }
        readonly property ListView viewport: ListView.view
        property Component rowComponent: Component {
          FileRow {
            index: detailsSlot.index
            splitPane: detailsSlot.secondary
          }
        }
        property Component placeholderComponent: Component {
          CollapsedPlaceholderCell {}
        }
        sourceComponent: detailsSlot.collapsedPlaceholder
          ? detailsSlot.placeholderComponent : detailsSlot.rowComponent
      }

      component CompactSlot: FileViewSlot {
        id: compactSlot
        mode: "list"
        width: secondary ? root.splitListColumnWidth : root.listColumnWidth
        height: secondary ? root.splitRowHeight : root.rowHeight
        GridView.onPooled: compactSlot.pooled = true
        GridView.onReused: compactSlot.pooled = false
        readonly property var viewport: viewportOverride ?? GridView.view
        sourceComponent: CompactRow {
          index: compactSlot.index
          splitPane: compactSlot.secondary
        }
      }

      component GridSlot: FileViewSlot {
        id: gridSlot
        mode: "icons"
        width: secondary ? root.splitCellWidth : root.cellWidth
        height: secondary ? root.splitCellHeight : root.cellHeight
        GridView.onPooled: gridSlot.pooled = true
        GridView.onReused: gridSlot.pooled = false
        readonly property var viewport: viewportOverride ?? GridView.view
        sourceComponent: GridCell {
          index: gridSlot.index
          splitPane: gridSlot.secondary
        }
      }

      component GroupHeaderBar: Item {
        id: headerBar
        property string label: ""
        property int count: 0
        property bool collapsed: false
        property bool first: true
        property bool splitPane: false
        property string groupId: ""
        readonly property int headerFontPx: headerBar.splitPane
          ? root.splitGroupHeaderFont : root.groupHeaderFont
        readonly property int headerHeightPx: headerBar.splitPane
          ? root.splitGroupHeaderHeight : root.groupHeaderHeight
        readonly property int chevronPx: Math.max(12, Math.min(20, headerFontPx + 2))
        Component.onCompleted: root._registerGroupHeader(headerBar)
        Component.onDestruction: root._unregisterGroupHeader(headerBar)

        objectName: "fileManagerGroupHeader"
        width: parent ? parent.width : 0
        height: headerHeightPx

        Icon {
          id: headerChevron
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          width: headerBar.chevronPx
          height: headerBar.chevronPx
          size: headerBar.chevronPx
          name: "chevron-right"
          colorKey: "foreground_1"
          opacity: 0.72
          rotation: headerBar.collapsed ? 0 : 90
          Behavior on rotation {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }
        Text {
          anchors.left: headerChevron.right
          anchors.leftMargin: Math.max(4, Math.round(headerBar.headerFontPx * 0.36))
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          text: headerBar.label + " (" + Math.max(0, headerBar.count) + ")"
          color: Ui.tint("foreground_1", 0.62)
          font.family: Ui.fontFamily
          font.pixelSize: headerBar.headerFontPx
          font.bold: true
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          visible: !headerBar.first
          height: 1
          color: Ui.solid("background_3")
          opacity: 0.65
        }
      }

      component DetailsGroupHeader: Item {
        id: sectionBand
        required property string section
        property bool splitPane: false
        property var owningView: null
        property string groupId: ""
        property int groupCount: 0
        property bool collapsed: false
        property bool first: true
        readonly property string sectionText: String(section)
        readonly property bool groupingOn: sectionText !== ""
        function refresh() {
          root._prepareDetailGroupHeader(sectionBand)
        }
        Component.onCompleted: refresh()
        onSectionTextChanged: refresh()
        onSplitPaneChanged: refresh()
        Connections {
          target: root
          function on_MainGroupsRevisionChanged() {
            if (!sectionBand.splitPane) sectionBand.refresh()
          }
          function on_SplitGroupsRevisionChanged() {
            if (sectionBand.splitPane) sectionBand.refresh()
          }
        }

        width: owningView ? owningView.width : 0
        height: groupingOn
          ? (sectionBand.splitPane ? root.splitGroupHeaderHeight : root.groupHeaderHeight) : 0
        visible: groupingOn
        GroupHeaderBar {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          visible: sectionBand.sectionText !== ""
          splitPane: sectionBand.splitPane
          groupId: sectionBand.groupId
          label: sectionBand.sectionText
          count: sectionBand.groupCount
          collapsed: sectionBand.collapsed
          first: sectionBand.first
        }
      }

      component GroupChunkIcons: Item {
        id: chunkIcons
        property int chunkIndex: -1
        property var chunkList: []
        property var outerView: null
        property bool splitPane: false
        property bool _ready: false
        property string _registeredPath: ""
        readonly property var meta: chunkList && chunkIndex >= 0
          ? (chunkList[chunkIndex] ?? null) : null
        readonly property string chunkPath: meta ? String(meta.path ?? "") : ""
        readonly property int chunkCount: meta ? Number(meta.chunkCount) || 0 : 0
        readonly property bool showHeader: meta ? meta.showHeader === true : false
        readonly property int headerH: chunkIcons.splitPane
          ? root.splitGroupHeaderHeight : root.groupHeaderHeight
        readonly property real cellW: chunkIcons.splitPane
          ? root.splitCellWidth : root.cellWidth
        readonly property real cellH: chunkIcons.splitPane
          ? root.splitCellHeight : root.cellHeight

        width: outerView ? outerView.width : 0
        height: (showHeader ? headerH : 0) + body.height

        function _syncRegistration() {
          if (!_ready || !outerView) return
          if (_registeredPath === chunkPath) return
          if (_registeredPath !== "")
            outerView._unregisterChunk(_registeredPath, chunkIcons)
          _registeredPath = chunkPath
          if (_registeredPath !== "")
            outerView._registerChunk(_registeredPath, chunkIcons)
        }

        Component.onCompleted: { _ready = true; _syncRegistration() }
        Component.onDestruction: if (outerView && _registeredPath !== "")
          outerView._unregisterChunk(_registeredPath, chunkIcons)
        onChunkPathChanged: _syncRegistration()
        onOuterViewChanged: _syncRegistration()
        onHeightChanged: if (outerView && _registeredPath !== "")
          outerView._onChunkHeightChanged(_registeredPath, chunkIcons)

        GroupHeaderBar {
          visible: chunkIcons.showHeader
          width: parent.width
          splitPane: chunkIcons.splitPane
          groupId: chunkIcons.meta ? String(chunkIcons.meta.groupId ?? "") : ""
          label: chunkIcons.meta ? String(chunkIcons.meta.label ?? "") : ""
          count: chunkIcons.meta ? Number(chunkIcons.meta.count) || 0 : 0
          collapsed: chunkIcons.meta ? chunkIcons.meta.collapsed === true : false
          first: chunkIcons.meta ? chunkIcons.meta.first === true : false
        }
        GridView {
          id: body
          anchors.top: parent.top
          anchors.topMargin: chunkIcons.showHeader ? chunkIcons.headerH : 0
          width: parent.width
          height: {
            const cols = Math.max(1, Math.floor(width / chunkIcons.cellW))
            return Math.ceil(chunkIcons.chunkCount / cols) * chunkIcons.cellH
          }
          Behavior on height {
            enabled: root._groupAnimating && MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
          interactive: false
          clip: true
          model: chunkIcons.chunkCount
          cellWidth: chunkIcons.cellW
          cellHeight: chunkIcons.cellH
          reuseItems: true
          boundsBehavior: Flickable.StopAtBounds
          add: GroupAddTransition {}
          remove: GroupRemoveTransition {}
          displaced: GroupDisplacedTransition {}
          delegate: GridSlot {
            secondary: chunkIcons.splitPane
            indexOffset: chunkIcons.meta
              ? Number(chunkIcons.meta.firstDisplayIndex) || 0 : 0
            viewportOverride: chunkIcons.outerView
          }
        }
      }

      component GroupChunkList: Item {
        id: chunkList
        property int chunkIndex: -1
        property var chunkListData: []
        property var outerView: null
        property bool splitPane: false
        property bool _ready: false
        property string _registeredPath: ""
        readonly property var meta: chunkListData && chunkIndex >= 0
          ? (chunkListData[chunkIndex] ?? null) : null
        readonly property string chunkPath: meta ? String(meta.path ?? "") : ""
        readonly property int chunkCount: meta ? Number(meta.chunkCount) || 0 : 0
        readonly property bool showHeader: meta ? meta.showHeader === true : false
        readonly property int headerH: chunkList.splitPane
          ? root.splitGroupHeaderHeight : root.groupHeaderHeight
        readonly property real colW: chunkList.splitPane
          ? root.splitListColumnWidth : root.listColumnWidth
        readonly property real rowH: chunkList.splitPane
          ? root.splitRowHeight : root.rowHeight
        readonly property real bodyH: {
          if (chunkCount <= 0) return 0
          const cols = Math.max(1, Math.floor(width / colW))
          return FileListLayout.balancedRowsPerCol(chunkCount, cols) * rowH
        }

        width: outerView ? outerView.width : 0
        height: (showHeader ? headerH : 0) + body.height

        function _syncRegistration() {
          if (!_ready || !outerView) return
          if (_registeredPath === chunkPath) return
          if (_registeredPath !== "")
            outerView._unregisterChunk(_registeredPath, chunkList)
          _registeredPath = chunkPath
          if (_registeredPath !== "")
            outerView._registerChunk(_registeredPath, chunkList)
        }

        Component.onCompleted: { _ready = true; _syncRegistration() }
        Component.onDestruction: if (outerView && _registeredPath !== "")
          outerView._unregisterChunk(_registeredPath, chunkList)
        onChunkPathChanged: _syncRegistration()
        onOuterViewChanged: _syncRegistration()
        onHeightChanged: if (outerView && _registeredPath !== "")
          outerView._onChunkHeightChanged(_registeredPath, chunkList)

        GroupHeaderBar {
          visible: chunkList.showHeader
          width: parent.width
          splitPane: chunkList.splitPane
          groupId: chunkList.meta ? String(chunkList.meta.groupId ?? "") : ""
          label: chunkList.meta ? String(chunkList.meta.label ?? "") : ""
          count: chunkList.meta ? Number(chunkList.meta.count) || 0 : 0
          collapsed: chunkList.meta ? chunkList.meta.collapsed === true : false
          first: chunkList.meta ? chunkList.meta.first === true : false
        }
        GridView {
          id: body
          anchors.top: parent.top
          anchors.topMargin: chunkList.showHeader ? chunkList.headerH : 0
          width: parent.width
          height: chunkList.bodyH
          Behavior on height {
            enabled: root._groupAnimating && MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
          interactive: false
          clip: true
          flow: GridView.FlowTopToBottom
          model: chunkList.chunkCount
          cellWidth: chunkList.colW
          cellHeight: chunkList.rowH
          reuseItems: true
          boundsBehavior: Flickable.StopAtBounds
          add: GroupAddTransition {}
          remove: GroupRemoveTransition {}
          displaced: GroupDisplacedTransition {}
          delegate: CompactSlot {
            secondary: chunkList.splitPane
            indexOffset: chunkList.meta
              ? Number(chunkList.meta.firstDisplayIndex) || 0 : 0
            viewportOverride: chunkList.outerView
          }
        }
      }

      // Virtualized chunk list: the outer Flickable owns exact chunk geometry
      // computed from the descriptor data, while only chunks intersecting the
      // viewport are realized. Variable-height group chunks therefore never
      // depend on ListView's average-size estimates, and a chunk changing
      // height (collapse/expand animation, zoom, resize) updates following
      // chunk positions directly.
      component GroupedChunkView: Flickable {
        id: groupView
        property var chunkData: []
        property bool splitPane: false
        property bool listMode: false

        property var _prefix: []
        property var _heights: []
        property var _pathIndex: ({})
        property real _blockHeight: 0
        property var _visiblePaths: []
        property var _items: ({})
        property real _contentHeight: 0
        property bool _recomputing: false
        property bool _refreshing: false
        property bool _ready: false

        readonly property int count: Array.isArray(chunkData) ? chunkData.length : 0

        contentWidth: width
        contentHeight: _contentHeight
        clip: true
        interactive: false
        boundsBehavior: Flickable.StopAtBounds

        function _metricIconCellWidth() {
          return groupView.splitPane ? root.splitCellWidth : root.cellWidth
        }

        function _metricIconCellHeight() {
          return groupView.splitPane ? root.splitCellHeight : root.cellHeight
        }

        function _metricCompactColumnWidth() {
          return groupView.splitPane ? root.splitListColumnWidth : root.listColumnWidth
        }

        function _metricCompactRowHeight() {
          return groupView.splitPane ? root.splitRowHeight : root.rowHeight
        }

        function _metricHeaderHeight() {
          return groupView.splitPane ? root.splitGroupHeaderHeight : root.groupHeaderHeight
        }

        function _chunkHeight(meta) {
          if (!meta) return 0
          const header = meta.showHeader === true ? _metricHeaderHeight() : 0
          const chunkCount = Math.max(0, Number(meta.chunkCount) || 0)
          if (chunkCount <= 0) return header
          const w = Math.max(1, groupView.width)
          if (!groupView.listMode) {
            const cols = Math.max(1, Math.floor(w / Math.max(1, _metricIconCellWidth())))
            return header + Math.ceil(chunkCount / cols) * _metricIconCellHeight()
          }
          const cols = Math.max(1, Math.floor(w / Math.max(1, _metricCompactColumnWidth())))
          return header + FileListLayout.balancedRowsPerCol(chunkCount, cols) * _metricCompactRowHeight()
        }

        function _itemForPath(path) {
          const item = _items[path]
          return item !== undefined ? item : null
        }

        function _activeItem(index) {
          const data = chunkData
          const meta = data && index >= 0 && index < data.length ? data[index] : null
          return meta ? _itemForPath(String(meta.path ?? "")) : null
        }

        function _liveTotal() {
          let total = _blockHeight
          if (!root._groupAnimating) return total
          const keys = Object.keys(_items)
          for (let i = 0; i < keys.length; i++) {
            const path = keys[i]
            const idx = Number(_pathIndex[path])
            if (!Number.isFinite(idx) || idx < 0 || idx >= _heights.length) continue
            const item = _items[path]
            if (!item) continue
            total += item.height - (Number(_heights[idx] ?? 0) || 0)
          }
          return total
        }

        function _syncContentHeight() {
          _contentHeight = Math.max(0, _liveTotal())
        }

        function _liveYForIndex(index) {
          let y = Number(_prefix[index] ?? 0) || 0
          if (!root._groupAnimating) return y
          const keys = Object.keys(_items)
          for (let i = 0; i < keys.length; i++) {
            const path = keys[i]
            const idx = Number(_pathIndex[path])
            if (!Number.isFinite(idx) || idx < 0 || idx >= index) continue
            const item = _items[path]
            if (!item) continue
            y += item.height - (Number(_heights[idx] ?? 0) || 0)
          }
          return y
        }

        function _layoutItems() {
          const keys = Object.keys(_items)
          for (let i = 0; i < keys.length; i++) {
            const path = keys[i]
            const idx = Number(_pathIndex[path])
            const item = _items[path]
            if (!item || !Number.isFinite(idx) || idx < 0) continue
            const y = _liveYForIndex(idx)
            if (item.y !== y) item.y = y
          }
        }

        function _recomputeLayout() {
          if (_recomputing) return
          _recomputing = true
          const data = Array.isArray(chunkData) ? chunkData : []
          const heights = new Array(data.length)
          const prefix = new Array(data.length)
          const pathIndex = {}
          let y = 0
          for (let i = 0; i < data.length; i++) {
            const meta = data[i]
            const path = meta ? String(meta.path ?? "") : ""
            if (path !== "") pathIndex[path] = i
            prefix[i] = y
            const h = _chunkHeight(meta)
            heights[i] = h
            y += h
          }
          _prefix = prefix
          _heights = heights
          _pathIndex = pathIndex
          _blockHeight = y
          _recomputing = false
          _syncContentHeight()
        }

        function _syncVisibleModel(desired) {
          // Keep existing ListModel rows so Repeater preserves their
          // delegates; only insert/remove rows at the range edges.
          for (let i = _visiblePaths.length - 1; i >= 0; i--) {
            if (desired.indexOf(_visiblePaths[i]) < 0) {
              visibleChunksModel.remove(i)
              _visiblePaths.splice(i, 1)
            }
          }
          for (let pos = 0; pos < desired.length; pos++) {
            const path = desired[pos]
            if (pos < _visiblePaths.length && _visiblePaths[pos] === path) continue
            const existing = _visiblePaths.indexOf(path, pos)
            if (existing >= 0) {
              visibleChunksModel.move(existing, pos)
              const moved = _visiblePaths.splice(existing, 1)[0]
              _visiblePaths.splice(pos, 0, moved)
            } else {
              visibleChunksModel.insert(pos, { chunkPath: path })
              _visiblePaths.splice(pos, 0, path)
            }
          }
          while (_visiblePaths.length > desired.length) {
            visibleChunksModel.remove(_visiblePaths.length - 1)
            _visiblePaths.pop()
          }
          _visiblePaths = desired.slice()
        }

        function _refreshVisibleRange() {
          if (_refreshing) return
          const total = count
          let found = []
          if (total > 0) {
            const margin = Math.max(_metricHeaderHeight(), 160)
            const top = Math.max(0, contentY - margin)
            const bottom = contentY + Math.max(1, height) + margin
            let lo = 0
            let hi = total - 1
            let first = total
            while (lo <= hi) {
              const mid = (lo + hi) >> 1
              const end = (Number(_prefix[mid] ?? 0) || 0)
                + (Number(_heights[mid] ?? 0) || 0)
              if (end > top) {
                first = mid
                hi = mid - 1
              } else {
                lo = mid + 1
              }
            }
            for (let i = first; i < total; i++) {
              const start = Number(_prefix[i] ?? 0) || 0
              if (start > bottom) break
              found.push(i)
            }
          }
          _refreshing = true
          const data = Array.isArray(chunkData) ? chunkData : []
          const pathSet = new Set()
          for (let i = 0; i < found.length; i++) {
            const meta = data[found[i]]
            const path = meta ? String(meta.path ?? "") : ""
            if (path !== "") pathSet.add(path)
          }
          if (root._groupAnimating && _visiblePaths.length > 0) {
            for (let i = 0; i < _visiblePaths.length; i++) {
              const path = _visiblePaths[i]
              if (_pathIndex[path] !== undefined) pathSet.add(path)
            }
          }
          const visibleIndices = []
          for (const path of pathSet) {
            const idx = Number(_pathIndex[path])
            if (Number.isFinite(idx) && idx >= 0 && idx < total) visibleIndices.push(idx)
          }
          visibleIndices.sort((a, b) => a - b)
          const desired = []
          for (let i = 0; i < visibleIndices.length; i++) {
            const meta = data[visibleIndices[i]]
            const path = meta ? String(meta.path ?? "") : ""
            if (path !== "") desired.push(path)
          }
          _syncVisibleModel(desired)
          _refreshing = false
        }

        function _registerChunk(path, item) {
          if (path === "" || !item) return
          _items[path] = item
          const idx = Number(_pathIndex[path])
          if (Number.isFinite(idx) && idx >= 0) {
            const y = _liveYForIndex(idx)
            if (item.y !== y) item.y = y
          }
          _syncContentHeight()
          _layoutItems()
        }

        function _unregisterChunk(path, item) {
          if (_items[path] === item) delete _items[path]
          _syncContentHeight()
          _layoutItems()
        }

        function _onChunkHeightChanged(path, item) {
          if (_items[path] !== item) return
          _syncContentHeight()
          _layoutItems()
        }

        function _anchorSnapshot() {
          const idx = indexAt(contentX + 2, contentY + 2)
          if (idx < 0) return null
          const item = _activeItem(idx)
          const y = item ? item.y : _liveYForIndex(idx)
          const h = item ? item.height : (Number(_heights[idx] ?? 0) || 0)
          return {
            index: idx,
            fraction: h > 0 ? Math.max(0, Math.min(1, (contentY - y) / h)) : 0
          }
        }

        function _restoreAnchor(anchor) {
          if (!anchor || anchor.index < 0 || anchor.index >= count) return
          const idx = anchor.index
          const item = _activeItem(idx)
          const y = _liveYForIndex(idx)
          const h = root._groupAnimating && item
            ? item.height : (Number(_heights[idx] ?? 0) || 0)
          const maxY = Math.max(0, _contentHeight - height)
          contentY = Math.max(0, Math.min(maxY,
            y + anchor.fraction * Math.max(0, h)))
          _refreshVisibleRange()
          _layoutItems()
        }

        function _metricsChanged() {
          if (!_ready) return
          const anchor = _anchorSnapshot()
          _recomputeLayout()
          _refreshVisibleRange()
          _layoutItems()
          _restoreAnchor(anchor)
        }

        function _initialLayout() {
          _ready = true
          _recomputeLayout()
          _refreshVisibleRange()
          _layoutItems()
        }

        function forceLayout() {
          _recomputeLayout()
          _refreshVisibleRange()
          _layoutItems()
        }

        function itemAtIndex(index) {
          return _activeItem(index)
        }

        function indexAt(x, y) {
          if (count <= 0 || x < 0 || x > width || y < 0) return -1
          const keys = Object.keys(_items)
          for (let i = 0; i < keys.length; i++) {
            const path = keys[i]
            const idx = Number(_pathIndex[path])
            const item = _items[path]
            if (!item || !Number.isFinite(idx) || idx < 0 || item.height <= 0) continue
            if (y >= item.y && y < item.y + item.height) return idx
          }
          let lo = 0
          let hi = count - 1
          while (lo <= hi) {
            const mid = (lo + hi) >> 1
            const start = Number(_prefix[mid] ?? 0) || 0
            const end = start + (Number(_heights[mid] ?? 0) || 0)
            if (y < start) hi = mid - 1
            else if (y >= end) lo = mid + 1
            else return mid
          }
          return -1
        }

        function positionViewAtIndex(index, mode) {
          if (index < 0 || index >= count) return
          const start = _liveYForIndex(index)
          const item = _activeItem(index)
          const size = item ? item.height : (Number(_heights[index] ?? 0) || 0)
          let target = contentY
          if (mode === ListView.Center) {
            target = start + size / 2 - height / 2
          } else if (mode === ListView.End) {
            target = start + size - height
          } else if (mode === ListView.Contain || mode === ListView.Visible) {
            if (start < contentY) target = start
            else if (start + size > contentY + height) target = start + size - height
          } else {
            target = start
          }
          const maxY = Math.max(0, _contentHeight - height)
          contentY = Math.max(0, Math.min(maxY, target))
          _refreshVisibleRange()
          _layoutItems()
        }

        function positionViewAtBeginning() {
          contentY = 0
          _refreshVisibleRange()
          _layoutItems()
        }

        function positionViewAtEnd() {
          contentY = Math.max(0, _contentHeight - height)
          _refreshVisibleRange()
          _layoutItems()
        }

        Connections {
          target: groupView
          function onChunkDataChanged() {
            if (!groupView._ready) return
            groupView._recomputeLayout()
            groupView._refreshVisibleRange()
            groupView._layoutItems()
          }
          function onWidthChanged() {
            groupView._metricsChanged()
          }
          function onHeightChanged() {
            if (!groupView._ready) return
            groupView._refreshVisibleRange()
            groupView._layoutItems()
          }
          function onContentYChanged() {
            if (!groupView._ready) return
            groupView._refreshVisibleRange()
            groupView._layoutItems()
          }
          function onSplitPaneChanged() {
            groupView._metricsChanged()
          }
          function onListModeChanged() {
            groupView._metricsChanged()
          }
        }

        Connections {
          target: root
          function onZoomChanged() { groupView._metricsChanged() }
          function onSplitZoomChanged() { groupView._metricsChanged() }
          function onRowHeightChanged() { groupView._metricsChanged() }
          function onSplitRowHeightChanged() { groupView._metricsChanged() }
          function onListColumnWidthChanged() { groupView._metricsChanged() }
          function onSplitListColumnWidthChanged() { groupView._metricsChanged() }
          function onGroupHeaderHeightChanged() { groupView._metricsChanged() }
          function onSplitGroupHeaderHeightChanged() { groupView._metricsChanged() }
        }

        QtObject {
          Component.onCompleted: groupView._initialLayout()
        }

        ListModel {
          id: visibleChunksModel
        }

        Repeater {
          model: groupView.listMode ? [] : visibleChunksModel
          delegate: GroupChunkIcons {
            required property string chunkPath
            chunkIndex: Number(groupView._pathIndex[chunkPath] ?? -1)
            chunkList: groupView.chunkData
            outerView: groupView
            splitPane: groupView.splitPane
          }
        }

        Repeater {
          model: groupView.listMode ? visibleChunksModel : []
          delegate: GroupChunkList {
            required property string chunkPath
            chunkIndex: Number(groupView._pathIndex[chunkPath] ?? -1)
            chunkListData: groupView.chunkData
            outerView: groupView
            splitPane: groupView.splitPane
          }
        }
      }

      component GitSignBar: Item {
        id: sign

        property var colors: []
        property real thickness: 2
        property real length: 14

        visible: sign.colors.length > 0
        width: sign.thickness
        height: sign.length

        Repeater {
          model: sign.colors

          Rectangle {
            required property int index
            required property var modelData

            readonly property int count: sign.colors.length
            readonly property real gap: count > 1 ? 1 : 0

            width: sign.thickness
            height: Math.max(1, (sign.length - gap * (count - 1)) / count)
            y: index * (height + gap)
            radius: width / 2
            color: modelData
          }
        }
      }

      component FileRow: Rectangle {
        id: row
        objectName: "fileManagerFileRow"
        required property int index
        property bool splitPane: false
        // A fading-out view still has visible rename fields; only the mode on
        // screen may take focus and set the base selection.
        readonly property bool viewCurrent: row.splitPane
          ? root.splitViewMode === "details" : root.mainViewMode === "details"
        readonly property DetailsSlot slot: parent
        readonly property bool pooled: slot?.pooled ?? false
        readonly property var paneRows: row.splitPane ? root._splitViewModelRows : root._viewModelRows
        readonly property var entry: root._renderEntryFor(row.paneRows, index)
        readonly property bool treeMode: (row.splitPane
          ? (root.splitTreeActive || root._splitTreeModeClosing)
          : (root.treeActive || root._treeModeClosing))
          || root._treeRowChevronWidth(row.splitPane) > 0.01
        readonly property int treeDepth: row.treeMode
          ? root._treeRowDepth(row.entry, row.splitPane) : 0
        readonly property real treeIndent: row.treeDepth * root.treeIndentWidth
        readonly property bool treeExpanded: row.treeMode
          && row.entry?.isDir === true
          && root._treeRowExpanded(row.entry, row.splitPane)
        readonly property bool treeOpening: row.treeMode
          && root._treeRowOpening(row.entry, row.splitPane)
        readonly property bool treeClosing: row.treeMode
          && root._treeRowClosing(row.entry, row.splitPane)
        readonly property real treeChevronWidth:
          root._treeRowChevronWidth(row.splitPane)
        readonly property real treeChevronSlotWidth:
          root._treeChevronSlotWidth(row.splitPane)
        readonly property bool treeEmpty: row.treeMode
          && row.entry?.isDir === true
          && root._treeFolderEmpty(row.entry, row.splitPane)
        readonly property int stripeIndex: (row.splitPane
          ? root._splitRowIndex : root._rowIndex).byKey[root._rowIdentity(row.entry)]
          ?? row.index
        readonly property int treeStripe: row.treeMode && row.paneRows
          ? Math.max(0, Math.min(2, Number(row.entry?.stripe ?? 0))) : 0
        // Recycled delegates are parked at index -1. Folding the index into
        // this property makes reuse invalidate it, so the rename field cannot
        // keep a stale `visible` value from the pool.
        readonly property bool renaming: !row.splitPane && row.index >= 0
          && root.renamingPath !== ""
          && root.renamingPath === String(row.entry.path ?? "")
        readonly property bool picked: row.splitPane
          ? root._splitSelectedLookup[root._rowIdentity(row.entry)] === true
          : root._selectedLookup[root._rowIdentity(row.entry)] === true
        readonly property bool cutPending:
          root._cutLookup[root._rowIdentity(row.entry)] === true
        readonly property bool dropTarget: root._dragActive
          && root._dragDropFolderPane === (row.splitPane ? "split" : "main")
          && root._dragDropFolder === String(row.entry.path ?? "")
        opacity: row.cutPending ? 0.5 : 1
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        readonly property bool brokenLink: row.entry.broken === true
        readonly property bool restrictedFolder: root._restrictedFolder(row.entry, row.splitPane)
        readonly property bool hiddenName: String(row.entry.name).startsWith(".")
        readonly property bool searchResults: row.splitPane
          ? root.splitSearchOpen : root.searchOpen
        // Filter is local to this folder, so its rows keep the normal entry
        // presentation; only Search has a path that needs locating.
        readonly property bool searchMode: row.searchResults
          && (row.splitPane ? root.splitQueryMode === "search"
            : root.queryMode === "search")
        readonly property string searchHtml: root._searchMatchHtml(row.entry.name,
          row.splitPane ? root.splitSearchQuery : root.searchQuery)
        // Search matches the whole relative path, so the subtext carries the
        // matching run when the hit sits in a parent folder instead of the
        // entry's own name.
        readonly property string searchPathHtml: row.searchMode
          ? root._searchPathHtml(row.entry.path,
            row.splitPane ? root.splitSearchQuery : root.searchQuery) : ""
        readonly property bool pathHighlighted: row.searchMode
          && row.searchPathHtml !== "" && !subName.truncated
        readonly property int paneFont: row.splitPane ? root.splitViewFont : root.viewFont
        readonly property int paneIconSize: row.splitPane ? root.splitRowIconSize : root.rowIconSize
        radius: RoundingPolicy.radius
        clip: true
        border.width: row.dropTarget ? 1 : 0
        border.color: Ui.tint("accent", 0.8)
        color: row.dropTarget ? Ui.tint("accent", 0.22)
          : row.picked ? Ui.tint("accent", 0.16)
          : rowHover.containsMouse
            || (!row.splitPane && root._hoverPathIndex === row.index)
            ? Ui.tint("accent", 0.07)
          : row.treeMode
            ? (row.treeStripe === 1 ? Ui.tint("foreground_1", 0.035) : "transparent")
          : row.stripeIndex % 2 === 1 ? Ui.tint("foreground_1", 0.035) : "transparent"
        Rectangle {
          objectName: "fileManagerTreeSeam"
          visible: row.treeMode && row.entry?.treeSeam === true
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          height: 1
          z: 1
          color: row.treeStripe === 1
            ? Ui.solid("background_0")
            : Ui.tint("foreground_1", 0.035)
        }
        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: Ui.s
          opacity: row.hiddenName ? 0.7 : 1
          Item {
            id: rowLead
            width: row.paneIconSize + row.treeIndent + row.treeChevronSlotWidth
            height: row.paneIconSize
            anchors.verticalCenter: parent.verticalCenter
            clip: true
            RowArtwork {
              x: row.treeIndent + row.treeChevronSlotWidth
              anchors.verticalCenter: parent.verticalCenter
              iconSize: row.paneIconSize
              entry: row.entry
              restricted: row.restrictedFolder
              zoom: row.splitPane ? root.splitZoom : root.zoom
              thumbnailsActive: row.visible && row.index >= 0 && !row.pooled
                && (root?._inViewport(row.slot, row.slot?.viewport ?? null) ?? false)
              viewMode: "details"
            }
            Chevron {
              objectName: "fileManagerTreeChevron"
              x: row.treeIndent + Math.max(0,
                (row.treeChevronWidth - width) / 2)
              anchors.verticalCenter: parent.verticalCenter
              width: root.chevronSize
              height: root.chevronSize
              visible: row.treeMode && row.entry?.isDir === true
                && row.treeChevronWidth > 0.5
              enabled: !row.treeEmpty
              opacity: row.treeEmpty ? 0.32 : 1
              direction: row.treeExpanded && !row.treeEmpty ? "down" : "right"
              color: row.treeEmpty
                ? Ui.tint("foreground_1", 0.6)
                : (row.treeExpanded || rowHover.containsMouse
                    || (!row.splitPane && root._hoverPathIndex === row.index)
                  ? Ui.solid("accent") : Ui.tint("foreground_1", 0.72))
              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
              }
            }
          }
          Column {
            readonly property int baseNameWidth: row.splitPane
              ? root.splitNameColumnWidth : root.nameColumnWidth
            width: row.treeMode
              ? Math.max(60, baseNameWidth - row.treeIndent) : baseNameWidth
            anchors.verticalCenter: parent.verticalCenter
            spacing: 0
            // The label and the editor share one slot. Hiding the label would
            // shrink the centered column and lift the text by a pixel or two
            // the moment rename opens; fading it keeps the baseline still.
            Item {
              width: parent.width
              height: rowName.implicitHeight
              Text {
                id: rowName
                anchors.fill: parent
                opacity: row.renaming ? 0
                  : rowNameSearch.visible ? 0 : root._entryInkOpacity(row.entry)
                text: row.entry.name
                color: row.restrictedFolder ? Ui.tint("red", 0.9)
                  : row.brokenLink ? Ui.tint("red", 0.72) : Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: row.paneFont
                font.italic: row.entry.isSymlink === true
                elide: Text.ElideMiddle
                textFormat: Text.PlainText
              }
              // Rich text cannot be middle-elided by Qt, so the highlight only
              // takes over while the name fits; a name wider than the column
              // keeps the plain middle-elided label instead of losing its tail.
              Text {
                id: rowNameSearch
                objectName: "fileManagerSearchMatch"
                anchors.fill: parent
                visible: row.searchResults && !row.renaming
                  && row.searchHtml !== "" && !rowName.truncated
                text: row.searchHtml
                color: row.restrictedFolder ? Ui.tint("red", 0.9)
                  : row.brokenLink ? Ui.tint("red", 0.72) : Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: row.paneFont
                font.italic: row.entry.isSymlink === true
                horizontalAlignment: Text.AlignLeft
                verticalAlignment: Text.AlignVCenter
                wrapMode: Text.NoWrap
                clip: true
                textFormat: Text.RichText
              }
              TextInput {
                id: rowRename
                objectName: "fileManagerRowRename"
                anchors.fill: parent
                visible: row.renaming
                text: root.renameDraft
                color: Ui.solid("foreground_0")
                selectionColor: Ui.tint("accent", 0.45)
                selectedTextColor: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: row.paneFont
                enabled: !root.renameBusy
                selectByMouse: true
                clip: true
                onTextEdited: root.renameDraft = text
                onAccepted: root._commitRename()
                // Consume Return so the listing does not open the selected
                // row after the editor has already committed or cancelled.
                Keys.onPressed: (event) => {
                  if (event.key !== Qt.Key_Return && event.key !== Qt.Key_Enter) return
                  event.accepted = true
                  root._commitRename()
                }
                Keys.onEscapePressed: root._cancelRename()
                onVisibleChanged: if (visible && row.viewCurrent) {
                  root._selectRenameBase(rowRename)
                  Qt.callLater(function() {
                    if (rowRename.visible && row.viewCurrent) root._selectRenameBase(rowRename)
                  })
                }
                onEnabledChanged: if (enabled && visible && row.viewCurrent)
                  Qt.callLater(rowRename.forceActiveFocus)
              }
              // One TextInput carries one ink, so the illegal base is painted
              // over it as rich text while the extension keeps the normal
              // colour. The overlay fades in and out with the motion policy
              // and takes no input.
              Text {
                objectName: "fileManagerRowRenameInvalid"
                anchors.fill: parent
                visible: opacity > 0
                opacity: root.renameIllegal && row.renaming ? 1 : 0
                Behavior on opacity {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }
                text: root._renameHighlightHtml()
                textFormat: Text.RichText
                font.family: Ui.fontFamily
                font.pixelSize: row.paneFont
                horizontalAlignment: Text.AlignLeft
                verticalAlignment: Text.AlignVCenter
                wrapMode: Text.NoWrap
                clip: true
              }
            }
            Item {
              width: parent.width
              height: subName.implicitHeight
              visible: row.searchMode
                && root.renamingPath !== String(row.entry.path ?? "")
              Text {
                id: subName
                anchors.fill: parent
                // Kept laid out under the highlight so `truncated` stays a
                // real measurement of the elided plain label.
                opacity: row.pathHighlighted ? 0 : 1
                text: row.searchMode ? FilePickerModel.parentPath(row.entry.path) : ""
                color: Ui.tint("foreground_1", 0.48)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideMiddle
                textFormat: Text.PlainText
              }
              // Rich text cannot be middle-elided, so the highlight only takes
              // over while the path fits; a longer path keeps the plain label.
              Text {
                objectName: "fileManagerSearchPathMatch"
                anchors.fill: parent
                visible: row.pathHighlighted
                text: row.searchPathHtml
                color: Ui.tint("foreground_1", 0.48)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                horizontalAlignment: Text.AlignLeft
                verticalAlignment: Text.AlignVCenter
                wrapMode: Text.NoWrap
                clip: true
                textFormat: Text.RichText
              }
            }
          }
          Repeater {
            model: root.visibleDetailColumns
            delegate: Item {
              id: detailCell
              required property var modelData
              // A column with no fact for this entry still keeps its cell. A
              // missing fact is a dimmed centered dash; one the entry's kind
              // does not carry, such as a folder's size, stays blank.
              readonly property string cellText: root._detailColumnText(row.entry, modelData.key)
              readonly property string cellDisplay:
                root._detailColumnDisplay(row.entry, modelData.key)
              readonly property bool missingFact: cellDisplay === "-"
              readonly property bool gitColumn: detailCell.modelData.key === "git"
              readonly property int gitStatus: detailCell.gitColumn
                ? Number(row.entry.gitStatus ?? 0) : 0
              readonly property int gitStaged: detailCell.gitColumn
                ? Number(row.entry.gitStaged ?? 0) : 0
              readonly property int gitUnstaged: detailCell.gitColumn
                ? Number(row.entry.gitUnstaged ?? 0) : 0
              readonly property string gitCounts: detailCell.gitColumn
                ? String(row.entry.gitCounts ?? "") : ""
              readonly property string gitStagedCounts: detailCell.gitColumn
                ? String(row.entry.gitStagedCounts ?? "") : ""
              readonly property string gitUnstagedCounts: detailCell.gitColumn
                ? String(row.entry.gitUnstagedCounts ?? "") : ""
              readonly property var gitTokens: detailCell.gitColumn
                ? GitSigns.sideTokens(detailCell.gitStaged, detailCell.gitUnstaged,
                    detailCell.gitStagedCounts, detailCell.gitUnstagedCounts,
                    detailCell.gitStatus, detailCell.gitCounts) : []
              // The width is the live column geometry: every cell elides
              // inside it instead of bleeding over the next column.
              width: root._detailColumnWidth(detailCell.modelData.key)
              height: Math.max(row.paneFont * 1.35, 18)
              anchors.verticalCenter: parent?.verticalCenter
              Text {
                anchors.fill: parent
                visible: !detailCell.gitColumn
                text: detailCell.cellDisplay
                color: detailCell.missingFact ? Ui.tint("foreground_1", 0.34)
                  : Ui.tint("foreground_1", 0.68)
                font.family: Ui.fontFamily
                font.pixelSize: row.paneFont
                horizontalAlignment: detailCell.cellText === "" ? Text.AlignHCenter
                  : detailCell.modelData.alignRight ? Text.AlignRight : Text.AlignLeft
                verticalAlignment: Text.AlignVCenter
                rightPadding: detailCell.cellText !== "" && detailCell.modelData.alignRight ? 7 : 0
                elide: detailCell.cellText === "" ? Text.ElideNone
                  : detailCell.modelData.alignRight ? Text.ElideRight
                  : detailCell.modelData.key === "type" ? Text.ElideMiddle : Text.ElideRight
                clip: true
                wrapMode: Text.NoWrap
                textFormat: Text.PlainText
              }
              Row {
                id: gitCell
                visible: detailCell.gitTokens.length > 0
                anchors.fill: parent
                spacing: 7
                clip: true
                Repeater {
                  model: detailCell.gitTokens
                  delegate: Rectangle {
                    required property var modelData
                    readonly property bool staged: modelData.staged === true
                    anchors.verticalCenter: parent.verticalCenter
                    width: tokenLabel.implicitWidth + (staged ? 8 : 0)
                    height: Math.max(row.paneFont * 1.25, 15)
                    radius: 0
                    color: staged ? Ui.tint(modelData.colorKey, 0.16) : "transparent"
                    Text {
                      id: tokenLabel
                      anchors.centerIn: parent
                      text: modelData.text
                      color: Ui.tint(modelData.colorKey,
                        GitSigns.colorAlpha(modelData.colorKey))
                      font.family: Ui.fontFamily
                      font.pixelSize: row.paneFont
                      textFormat: Text.PlainText
                    }
                  }
                }
              }
            }
          }
        }
        // A contiguous selection is one outline, not one box per row: the
        // shared horizontal edges are omitted inside a run and painted only
        // at the run's first and last row.
        readonly property bool runAbove: row.picked && row.index > 0
          && (row.splitPane
            ? root._splitSelectedLookup[root._rowIdentity(row.paneRows[row.index - 1])] === true
            : root._selectedLookup[root._rowIdentity(row.paneRows[row.index - 1])] === true)
        readonly property bool runBelow: row.picked
          && row.index + 1 < row.paneRows.length
          && (row.splitPane
            ? root._splitSelectedLookup[root._rowIdentity(row.paneRows[row.index + 1])] === true
            : root._selectedLookup[root._rowIdentity(row.paneRows[row.index + 1])] === true)
        readonly property bool isolatedSelection: row.picked
          && !row.runAbove && !row.runBelow
        FileSelectionOutline {
          selected: row.picked
          joinAbove: row.runAbove
          joinBelow: row.runBelow
        }
        GitSignBar {
          objectName: "fileManagerGitSign"
          anchors.left: parent.left
          anchors.leftMargin: 3
          anchors.verticalCenter: parent.verticalCenter
          colors: root.gitColumnVisible ? []
            : root._gitSignColors(row.entry?.gitStatus ?? 0, row.entry?.gitStaged ?? 0, row.entry?.gitUnstaged ?? 0)
          length: Math.max(12, Math.min(20, row.height * 0.5))
          z: 2
          opacity: row.hiddenName ? 0.7 : 1
        }
        MouseArea {
          id: rowHover
          anchors.fill: parent
          enabled: !root.modalActive && row.entry.pending !== true
          hoverEnabled: !root.modalActive
          acceptedButtons: row.splitPane
            ? Qt.LeftButton | Qt.MiddleButton : Qt.RightButton
          cursorShape: Qt.ArrowCursor
          onEntered: {
            if (!row.splitPane) root._hoverPathIndex = row.index
            if (row.treeMode && row.entry?.isDir === true && !row.treeExpanded
                && row.entry?.pending !== true)
              root._treePrefetch(row.entry, row.splitPane)
          }
          onExited: {
            if (!row.splitPane && root._hoverPathIndex === row.index)
              root._hoverPathIndex = -1
            root._treePrefetchCancel(row.entry, row.splitPane)
          }
          onClicked: (mouse) => {
            if (row.splitPane) {
              if (mouse.button === Qt.MiddleButton) {
                if (row.entry.isDir === true)
                  root._openInNewTab(row.entry.path, false)
                return
              }
              if (mouse.button === Qt.LeftButton)
                root._selectSplitRow(row.entry.path)
              return
            }
            if (mouse.button === Qt.RightButton) {
              root._focusPane("main")
              root._openRowMenu(row.entry, mapToItem(content, mouse.x, mouse.y))
            }
          }
          onDoubleClicked: (mouse) => {
            if (root._dismissClickPending) {
              root._dismissClickPending = false
              return
            }
            if (!row.splitPane || mouse.button !== Qt.LeftButton) return
            if (row.treeMode && row.entry?.isDir === true) {
              root._toggleTreeRow(row.entry, true)
              return
            }
            root._activateSplitRow(row.entry)
          }
        }
        MouseArea {
          id: treeChevronHover
          objectName: "fileManagerTreeChevronHover"
          x: Ui.s + row.treeIndent
          y: parent ? Math.max(0, (parent.height - height) / 2) : 0
          width: row.treeChevronSlotWidth
          height: Math.max(root.chevronSize + 4, 18)
          z: 5
          acceptedButtons: Qt.NoButton
          hoverEnabled: row.treeEmpty
          onEntered: if (row.treeEmpty) {
            root._treeEmptyTipAnchor = treeChevronHover
            root._treeEmptyTipOpen = true
          }
          onExited: if (root._treeEmptyTipAnchor === treeChevronHover)
            root._treeEmptyTipOpen = false
          Component.onDestruction: {
            if (root._treeEmptyTipAnchor === treeChevronHover) {
              root._treeEmptyTipOpen = false
              root._treeEmptyTipAnchor = null
            }
          }
        }
      }

      component GridCell: Item {
        id: cell
        required property int index
        property bool splitPane: false
        readonly property bool viewCurrent: cell.splitPane
          ? root.splitViewMode === "icons" : root.mainViewMode === "icons"
        readonly property GridSlot slot: parent
        readonly property bool pooled: slot?.pooled ?? false
        readonly property bool inViewport:
          root?._inViewport(cell.slot, cell.slot?.viewport ?? null) ?? false
        // Nested grouped cells map through the outer viewport override; the
        // flat path keeps the same behavior through the same coordinate map.
        readonly property var paneRows: cell.splitPane ? root._splitViewModelRows : root._viewModelRows
        readonly property int paneIndex: cell.slot?.displayIndex ?? index
        readonly property var entry: root._renderEntryFor(cell.paneRows, cell.paneIndex)
        readonly property real outputOpacity: root._outputInkOpacity(cell.entry)
        readonly property real inkOpacity: cell.entry.hidden === true ? 1 : cell.outputOpacity
        readonly property bool renaming: !cell.splitPane && cell.paneIndex >= 0
          && root.renamingPath !== ""
          && root.renamingPath === String(cell.entry.path ?? "")
        readonly property bool picked: cell.splitPane
          ? root._splitSelectedLookup[root._rowIdentity(cell.entry)] === true
          : root._selectedLookup[root._rowIdentity(cell.entry)] === true
        readonly property bool cutPending:
          root._cutLookup[root._rowIdentity(cell.entry)] === true
        readonly property bool dropTarget: root._dragActive
          && root._dragDropFolderPane === (cell.splitPane ? "split" : "main")
          && root._dragDropFolder === String(cell.entry.path ?? "")
        opacity: cell.cutPending ? 0.5 : 1
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        readonly property bool brokenLink: cell.entry.broken === true
        readonly property bool restrictedFolder: root._restrictedFolder(cell.entry, cell.splitPane)
        readonly property bool hiddenName: String(cell.entry.name).startsWith(".")
        readonly property bool searchResults: cell.splitPane
          ? root.splitSearchOpen : root.searchOpen
        readonly property string searchHtml: root._searchMatchHtml(cell.entry.name,
          cell.splitPane ? root.splitSearchQuery : root.searchQuery)
        readonly property int paneFont: cell.splitPane ? root.splitViewFont : root.viewFont
        readonly property int paneZoom: cell.splitPane ? root.splitZoom : root.zoom
        readonly property int labelLineHeight:
          FileListLayout.gridLabelLineHeight(Ui.fontS, cell.paneZoom)
        readonly property real artSize: FileListLayout.artSize(cell.paneZoom)
        Rectangle {
          id: cellBody
          objectName: "fileManagerGridCellBody"
          anchors.fill: parent
          anchors.margins: 3
          radius: RoundingPolicy.radius
          color: cell.dropTarget ? Ui.tint("accent", 0.22)
            : cell.picked ? Ui.tint("accent", 0.16)
            : cellHover.containsMouse ? Ui.tint("accent", 0.07) : "transparent"
          border.width: cell.dropTarget ? 1 : cell.picked ? 1 : 0
          border.color: cell.dropTarget ? Ui.tint("accent", 0.8)
            : Ui.tint("accent", 0.5)
          Column {
            anchors.top: parent.top
            // The selection fill fills the whole cell, so the preview needs
            // its own inset or the top edge crowds the image.
            anchors.topMargin: Ui.s
            anchors.horizontalCenter: parent.horizontalCenter
            spacing: 6
            opacity: cell.hiddenName ? 0.7 : 1
            // The artwork tile itself is the shared FileArtTile; this
            // supplies the File Manager's thumbnail policy and ink.
            FileArtTile {
              id: gridArt
              anchors.horizontalCenter: parent.horizontalCenter
              artObjectName: "fileManagerGridArt"
              checkerboardObjectName: "fileManagerGridCheckerboard"
              thumbnailObjectName: "fileManagerGridThumbnail"
              iconObjectName: "fileManagerGridIcon"
              entry: cell.entry
              artSize: cell.artSize
              signColors: root._gitSignColors(cell.entry.gitStatus ?? 0, cell.entry.gitStaged ?? 0, cell.entry.gitUnstaged ?? 0)
              zoom: cell.paneZoom
              engine: FileManagerBackend
              remoteMaxBytes: root.controller.app.remoteThumbnailBudget()
              localMaxBytes: root.controller.app.localThumbnailBudget()
              kindEnabled: root.controller.app.thumbnailsEnabled(
                String(cell.entry.path ?? "").startsWith("pending:")
                  || cell.entry.isDir === true ? "" : String(cell.entry.kind ?? ""), "icons")
              thumbnailActive: cell.visible && !cell.pooled
              thumbnailPaused: root.settingsOpen || root.thumbnailCacheBusy
              thumbnailPriority: cell.inViewport ? 1 : 0
              inkOpacity: cell.inkOpacity
              restricted: cell.restrictedFolder
              checkerOpacity: (1 - cell.outputOpacity) / (1 - root._stagedInkOpacity)
              checkerActive: !cell.pooled
              iconName: root._iconOf(cell.entry)
              iconColorKey: root._iconColorKey(cell.entry)
            }
            // The label keeps its fixed three-line slot while the editor is
            // up, so the name does not move when rename opens. A long name
            // wraps, then elides on the third line instead of growing the
            // cell or pushing the next grid row around.
            Item {
              objectName: "fileManagerGridLabelSlot"
              width: cell.width - 20
              height: cell.labelLineHeight * 3
              anchors.horizontalCenter: parent.horizontalCenter
              Text {
                id: gridLabel
                objectName: "fileManagerGridLabel"
                anchors.fill: parent
                opacity: cell.renaming ? 0
                  : gridLabelSearch.visible ? 0 : cell.inkOpacity
                text: cell.entry.name
                color: cell.brokenLink ? Ui.tint("red", 0.72) : Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: FileListLayout.gridLabelFont(Ui.fontS, cell.paneZoom)
                font.italic: cell.entry.isSymlink === true
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignTop
                elide: Text.ElideRight
                maximumLineCount: 3
                wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                textFormat: Text.PlainText
              }
              // Same trade as the rows: only a label that fits inside the
              // fixed three-line slot can use rich text, because Qt does not
              // elide it. A longer label keeps the plain wrapped slot.
              Text {
                id: gridLabelSearch
                objectName: "fileManagerSearchMatch"
                anchors.fill: parent
                visible: cell.searchResults && !cell.renaming
                  && cell.searchHtml !== "" && !gridLabel.truncated
                text: cell.searchHtml
                color: cell.brokenLink ? Ui.tint("red", 0.72) : Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: FileListLayout.gridLabelFont(Ui.fontS, cell.paneZoom)
                font.italic: cell.entry.isSymlink === true
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignTop
                maximumLineCount: 3
                wrapMode: Text.WrapAtWordBoundaryOrAnywhere
                clip: true
                textFormat: Text.RichText
              }
              TextInput {
                id: cellRename
                objectName: "fileManagerGridRename"
                anchors.fill: parent
                visible: cell.renaming
                text: root.renameDraft
                color: Ui.solid("foreground_0")
                selectionColor: Ui.tint("accent", 0.45)
                selectedTextColor: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: FileListLayout.gridLabelFont(Ui.fontS, cell.paneZoom)
                horizontalAlignment: TextInput.AlignHCenter
                enabled: !root.renameBusy
                selectByMouse: true
                clip: true
                onTextEdited: root.renameDraft = text
                onAccepted: root._commitRename()
                // Consume Return so the listing does not open the selected
                // row after the editor has already committed or cancelled.
                Keys.onPressed: (event) => {
                  if (event.key !== Qt.Key_Return && event.key !== Qt.Key_Enter) return
                  event.accepted = true
                  root._commitRename()
                }
                Keys.onEscapePressed: root._cancelRename()
                onVisibleChanged: if (visible && cell.viewCurrent) {
                  root._selectRenameBase(cellRename)
                  Qt.callLater(function() {
                    if (cellRename.visible && cell.viewCurrent) root._selectRenameBase(cellRename)
                  })
                }
                onEnabledChanged: if (enabled && visible && cell.viewCurrent)
                  Qt.callLater(cellRename.forceActiveFocus)
              }
              // The red base sits over the editor; the extension stays in the
              // normal ink. Opacity is the fade, and the Text ignores input.
              Text {
                objectName: "fileManagerGridRenameInvalid"
                anchors.fill: parent
                visible: opacity > 0
                opacity: root.renameIllegal && cell.renaming ? 1 : 0
                Behavior on opacity {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }
                text: root._renameHighlightHtml()
                textFormat: Text.RichText
                font.family: Ui.fontFamily
                font.pixelSize: FileListLayout.gridLabelFont(Ui.fontS, cell.paneZoom)
                horizontalAlignment: Text.AlignHCenter
                verticalAlignment: Text.AlignVCenter
                wrapMode: Text.NoWrap
                clip: true
              }
            }
          }
        }
        MouseArea {
          id: cellHover
          anchors.fill: parent
          enabled: !root.modalActive && cell.entry.pending !== true
          hoverEnabled: !root.modalActive
          acceptedButtons: cell.splitPane
            ? Qt.LeftButton | Qt.MiddleButton : Qt.RightButton
          cursorShape: Qt.ArrowCursor
          onEntered: if (!cell.splitPane) root._hoverPathIndex = cell.paneIndex
          onExited: if (!cell.splitPane && root._hoverPathIndex === cell.paneIndex)
            root._hoverPathIndex = -1
          onClicked: (mouse) => {
            if (cell.splitPane) {
              if (mouse.button === Qt.MiddleButton) {
                if (cell.entry.isDir === true)
                  root._openInNewTab(cell.entry.path, false)
                return
              }
              if (mouse.button === Qt.LeftButton)
                root._selectSplitRow(cell.entry.path)
              return
            }
            if (mouse.button === Qt.RightButton) {
              root._focusPane("main")
              root._openRowMenu(cell.entry, mapToItem(content, mouse.x, mouse.y))
            }
          }
          onDoubleClicked: (mouse) => {
            if (root._dismissClickPending) {
              root._dismissClickPending = false
              return
            }
            if (cell.splitPane && mouse.button === Qt.LeftButton)
              root._activateSplitRow(cell.entry)
          }
        }
      }

      // A conventional list row: a small icon beside the name. This is what
      // Windows Explorer calls List and Dolphin calls Compact — the details
      // columns belong to the details view, not to a headerless table.
      // The cell itself is the shared FileListRow presentation; this
      // wrapper supplies the File Manager's entry derivation, thumbnail
      // policy and ink, its rename/search name slot, and its pane input
      // (the split pane takes left/middle here, the main pane only the
      // context menu — left input and drags stay with the surface
      // rubber band, exactly as before).
      component CompactRow: FileListRow {
        id: compact
        objectName: "fileManagerCompactRow"
        required property int index
        property bool splitPane: false
        readonly property bool viewCurrent: compact.splitPane
          ? root.splitViewMode === "list" : root.mainViewMode === "list"
        readonly property CompactSlot slot: parent
        readonly property bool pooled: slot?.pooled ?? false
        readonly property var paneRows: compact.splitPane
          ? root._splitViewModelRows : root._viewModelRows
        readonly property int paneIndex: compact.slot?.displayIndex ?? index
        readonly property bool renaming: !compact.splitPane && compact.paneIndex >= 0
          && root.renamingPath !== ""
          && root.renamingPath === String(compact.entry.path ?? "")
        readonly property bool cutPending:
          root._cutLookup[root._rowIdentity(compact.entry)] === true
        opacity: compact.cutPending ? 0.5 : 1
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        readonly property bool brokenLink: compact.entry.broken === true
        readonly property bool restrictedFolder: root._restrictedFolder(compact.entry, compact.splitPane)
        readonly property bool hiddenName: String(compact.entry.name).startsWith(".")
        readonly property bool searchResults: compact.splitPane
          ? root.splitSearchOpen : root.searchOpen
        readonly property string searchHtml: root._searchMatchHtml(compact.entry.name,
          compact.splitPane ? root.splitSearchQuery : root.searchQuery)
        readonly property int paneFont: compact.splitPane ? root.splitViewFont : root.viewFont
        readonly property int paneIconSize: compact.splitPane ? root.splitRowIconSize : root.rowIconSize

        entry: root._renderEntryFor(compact.paneRows, compact.paneIndex)
        signColors: root._gitSignColors(compact.entry.gitStatus ?? 0, compact.entry.gitStaged ?? 0, compact.entry.gitUnstaged ?? 0)
        engine: FileManagerBackend
        iconSize: compact.paneIconSize
        fontSize: compact.paneFont
        zoom: compact.splitPane ? root.splitZoom : root.zoom
        picked: compact.splitPane
          ? root._splitSelectedLookup[root._rowIdentity(compact.entry)] === true
          : root._selectedLookup[root._rowIdentity(compact.entry)] === true
        dropTarget: root._dragActive
          && root._dragDropFolderPane === (compact.splitPane ? "split" : "main")
          && root._dragDropFolder === String(compact.entry.path ?? "")
        dimmed: compact.hiddenName
        artworkOpacity: root._entryInkOpacity(compact.entry)
        thumbnailsActive: compact.visible && compact.index >= 0 && !compact.pooled
          && (root?._inViewport(compact.slot, compact.slot?.viewport ?? null) ?? false)
        thumbnailsPaused: root.settingsOpen || root.thumbnailCacheBusy
        kindEnabled: root.controller.app.thumbnailsEnabled(compact.entry.kind, "list")
        remoteMaxBytes: root.controller.app.remoteThumbnailBudget()
        localMaxBytes: root.controller.app.localThumbnailBudget()
        iconName: root._iconOf(compact.entry)
        iconColorKey: compact.restrictedFolder ? "red" : root._iconColorKey(compact.entry)
        thumbnailObjectName: "fileManagerRowThumbnail"
        acceptedButtons: compact.splitPane
          ? Qt.LeftButton | Qt.MiddleButton : Qt.RightButton
        cursorShape: Qt.ArrowCursor
        hoverEnabled: !root.modalActive && compact.entry.pending !== true

        onClickedAt: (x, y, button) => {
          if (compact.splitPane) {
            if (button === Qt.MiddleButton) {
              if (compact.entry.isDir === true)
                root._openInNewTab(compact.entry.path, false)
              return
            }
            if (button === Qt.LeftButton)
              root._selectSplitRow(compact.entry.path)
            return
          }
          if (button === Qt.RightButton) {
            root._focusPane("main")
            root._openRowMenu(compact.entry, compact.mapToItem(content, x, y))
          }
        }
        onDoubleClickedAt: (x, y, button) => {
          if (root._dismissClickPending) {
            root._dismissClickPending = false
            return
          }
          if (compact.splitPane && button === Qt.LeftButton)
            root._activateSplitRow(compact.entry)
        }

        // The name slot: plain label, search-match highlight, rename
        // editor and its invalid-base overlay share one slot so the
        // name does not shift when the editor takes over — the File
        // Manager's pieces, supplied to the shared row by composition.
        labelContent: Component {
          Item {
            anchors.left: parent.left
            anchors.right: parent.right
            height: compactName.implicitHeight

            Text {
              id: compactName
              anchors.fill: parent
              opacity: compact.renaming ? 0
                : compactNameSearch.visible ? 0 : root._entryInkOpacity(compact.entry)
              text: compact.entry.name
              color: compact.restrictedFolder ? Ui.tint("red", 0.9)
                : compact.brokenLink ? Ui.tint("red", 0.72) : Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: compact.paneFont
              font.italic: compact.entry.isSymlink === true
              elide: Text.ElideMiddle
              textFormat: Text.PlainText
            }
            Text {
              id: compactNameSearch
              objectName: "fileManagerSearchMatch"
              anchors.fill: parent
              visible: compact.searchResults && !compact.renaming
                && compact.searchHtml !== "" && !compactName.truncated
              text: compact.searchHtml
              color: compact.restrictedFolder ? Ui.tint("red", 0.9)
                : compact.brokenLink ? Ui.tint("red", 0.72) : Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: compact.paneFont
              font.italic: compact.entry.isSymlink === true
              horizontalAlignment: Text.AlignLeft
              verticalAlignment: Text.AlignVCenter
              wrapMode: Text.NoWrap
              clip: true
              textFormat: Text.RichText
            }
            TextInput {
              id: compactRename
              objectName: "fileManagerListRename"
              anchors.fill: parent
              visible: compact.renaming
              text: root.renameDraft
              color: Ui.solid("foreground_0")
              selectionColor: Ui.tint("accent", 0.45)
              selectedTextColor: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: compact.paneFont
              enabled: !root.renameBusy
              selectByMouse: true
              clip: true
              onTextEdited: root.renameDraft = text
              onAccepted: root._commitRename()
              // Consume Return so the listing does not open the selected
              // row after the editor has already committed or cancelled.
              Keys.onPressed: (event) => {
                if (event.key !== Qt.Key_Return && event.key !== Qt.Key_Enter) return
                event.accepted = true
                root._commitRename()
              }
              Keys.onEscapePressed: root._cancelRename()
              onVisibleChanged: if (visible && compact.viewCurrent) {
                root._selectRenameBase(compactRename)
                Qt.callLater(function() {
                  if (compactRename.visible && compact.viewCurrent) root._selectRenameBase(compactRename)
                })
              }
              onEnabledChanged: if (enabled && visible && compact.viewCurrent)
                Qt.callLater(compactRename.forceActiveFocus)
            }
            // Same overlay as the other two editors: only the base turns
            // red, and the change eases in instead of snapping.
            Text {
              objectName: "fileManagerListRenameInvalid"
              anchors.fill: parent
              visible: opacity > 0
              opacity: root.renameIllegal && compact.renaming ? 1 : 0
              Behavior on opacity {
                enabled: MotionPolicy.enabled
                NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
              }
              text: root._renameHighlightHtml()
              textFormat: Text.RichText
              font.family: Ui.fontFamily
              font.pixelSize: compact.paneFont
              horizontalAlignment: Text.AlignLeft
              verticalAlignment: Text.AlignVCenter
              wrapMode: Text.NoWrap
              clip: true
            }
          }
        }

        // The search parent path under the name, as before: shown in
        // search results, hidden while this row is being renamed.
        subLabelContent: Component {
          Text {
            anchors.left: parent.left
            anchors.right: parent.right
            visible: compact.searchResults
              && root.renamingPath !== String(compact.entry.path ?? "")
            text: compact.searchResults ? FilePickerModel.parentPath(compact.entry.path) : ""
            color: Ui.tint("foreground_1", 0.48)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }
        }
      }

      // The breadcrumb strip. Each pane renders it twice: once visibly and
      // once hidden with the full list, purely to measure what the path needs
      // at the live font. Collapsing on that width (rather than on a segment
      // count) is what keeps a path that fits from being shortened.
      component BreadcrumbStrip: Row {
        id: strip
        property var items: []
        property string pane: "main"
        property string fullPath: ""
        height: 24
        spacing: 2
        Repeater {
          model: strip.items
          delegate: Row {
            required property int index
            required property var modelData
            height: strip.height
            spacing: 2
            Icon {
              visible: index > 0
              anchors.verticalCenter: parent.verticalCenter
              size: 11
              name: "chevron-right"
              colorKey: "foreground_1"
            }
            Crumb {
              anchors.verticalCenter: parent.verticalCenter
              label: modelData.label
              path: modelData.path
              fullPath: strip.fullPath
              ellipsis: modelData.ellipsis === true
              current: index === strip.items.length - 1
              onActivated: {
                if (modelData.ellipsis === true || modelData.path === "")
                  strip.pane === "split" ? root._openPathEditor("split")
                    : root._openPathEditor()
                else if (strip.pane === "split")
                  root._loadSplitDir(modelData.path, true)
                else
                  root._navigate(modelData.path, true)
              }
              onContextMenu: (point) => root._openPathCopyMenu(modelData.path, point)
            }
          }
        }
      }

      component Crumb: Rectangle {
        id: crumb
        property string label: ""
        property string path: ""
        property string fullPath: ""
        property bool current: false
        property bool ellipsis: false
        signal activated()
        signal contextMenu(point p)
        // No fixed cap: a crumb only elides when the strip itself runs out
        // of room, and the strip scrolls when the whole path cannot fit.
        implicitWidth: crumbLabel.implicitWidth + 14
        height: 24
        radius: RoundingPolicy.radius
        color: "transparent"
        Text {
          id: crumbLabel
          anchors.centerIn: parent
          width: implicitWidth
          text: crumb.ellipsis ? "..." : crumb.label
          color: crumb.current
            ? (crumbHover.containsMouse ? Ui.solid("accent") : Ui.solid("foreground_0"))
            : (crumbHover.containsMouse
              ? Ui.tint("foreground_1", 1.0) : Ui.tint("foreground_1", 0.7))
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          font.bold: crumb.current
          elide: Text.ElideRight
          horizontalAlignment: Text.AlignHCenter
          textFormat: Text.PlainText
          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }
        }
        MouseArea {
          id: crumbHover
          anchors.fill: parent
          hoverEnabled: true
          cursorShape: Qt.ArrowCursor
          acceptedButtons: Qt.LeftButton | Qt.RightButton
          onClicked: (mouse) => {
            if (mouse.button === Qt.RightButton)
              crumb.contextMenu(mapToItem(content, mouse.x, mouse.y))
            else
              crumb.activated()
          }
        }
        ToolTip {
          anchorItem: crumb
          text: crumb.fullPath
          open: crumb.ellipsis && crumb.fullPath !== "" && crumbHover.containsMouse
          suppressed: root.menuOpen
          side: "bottom"
          maxWidth: 520
        }
      }

      component ColumnHeader: Item {
        id: column
        property string label: ""
        property string key: ""
        property int colWidth: 100
        property bool alignRight: false
        property bool resizable: false
        property bool reorderable: false
        property bool sortable: true
        property string pane: "main"
        property real _dragOffset: 0
        property real _pressSceneX: 0
        property bool _reorderDragging: false
        readonly property bool sorted: column.key !== ""
          && column.key === (column.pane === "split" ? root.splitSortKey : root.prefs.sortKey)
        readonly property bool descending: column.pane === "split"
          ? root.splitSortDescending : root.prefs.sortDescending === true
        width: column.colWidth
        height: column.pane === "split" ? root.splitRowHeight : root.rowHeight
        transform: Translate { x: column._dragOffset }
        Behavior on x {
          enabled: MotionPolicy.enabled && !column._reorderDragging
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        Text {
          anchors.left: column.alignRight ? sortGlyphSlot.right : parent.left
          anchors.right: column.alignRight ? parent.right : sortGlyphSlot.left
          anchors.verticalCenter: parent.verticalCenter
          text: column.label
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: column.pane === "split" ? root.splitViewFont : root.viewFont
          font.bold: column.sorted
          horizontalAlignment: column.alignRight ? Text.AlignRight : Text.AlignLeft
          rightPadding: column.alignRight ? 7 : 0
          elide: Text.ElideRight
          textFormat: Text.PlainText
        }
        Item {
          id: sortGlyphSlot
          width: column.sorted ? 20 : 0
          anchors.right: column.alignRight ? undefined : parent.right
          anchors.left: column.alignRight ? parent.left : undefined
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          clip: true
          Icon {
            anchors.centerIn: parent
            size: 11
            name: "chevron-right"
            colorKey: "foreground_1"
            rotation: column.descending ? -90 : 90
          }
        }
        MouseArea {
          anchors.fill: parent
          acceptedButtons: Qt.LeftButton | Qt.RightButton
          cursorShape: column._reorderDragging ? Qt.ClosedHandCursor : Qt.ArrowCursor
          onPressed: (mouse) => {
            column._pressSceneX = mapToItem(content, mouse.x, 0).x
            column._dragOffset = 0
            column._reorderDragging = false
          }
          onPositionChanged: (mouse) => {
            if (!column.reorderable || !pressed || mouse.button !== Qt.LeftButton) return
            const sceneX = mapToItem(content, mouse.x, 0).x
            const offset = sceneX - column._pressSceneX
            if (!column._reorderDragging && Math.abs(offset) > 6)
              column._reorderDragging = true
            if (column._reorderDragging) column._dragOffset = offset
          }
          onReleased: (mouse) => {
            if (mouse.button === Qt.RightButton) {
              column._dragOffset = 0
              root._openColumnsMenu(mapToItem(content, mouse.x, mouse.y))
              return
            }
            if (column._reorderDragging) {
              const sceneX = mapToItem(content, mouse.x, 0).x
              column._dragOffset = 0
              column._reorderDragging = false
              root._reorderDetailColumn(column.key, sceneX, column.pane)
              return
            }
            column._dragOffset = 0
            if (column.sortable) root._setSort(column.key, column.pane)
          }
          onCanceled: {
            column._dragOffset = 0
            column._reorderDragging = false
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
          preventStealing: true
          z: 2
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

      // ------------------------------------------------------------- header
      Rectangle {
        id: header
        objectName: "fileManagerHeader"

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
          id: toolbarLeftRow
          anchors.left: parent.left
          anchors.leftMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          spacing: 2
          ToolbarButton {
            iconName: "chevron-left"
            tip: root.splitFocused ? "Back in split pane" : "Back"
            usable: root.splitFocused
              ? root._splitBack.length > 0 : root._back.length > 0
            onClicked: root._goBack()
          }
          ToolbarButton {
            iconName: "chevron-right"
            tip: root.splitFocused ? "Forward in split pane" : "Forward"
            usable: root.splitFocused
              ? root._splitForward.length > 0 : root._forward.length > 0
            onClicked: root._goForward()
          }
          ToolbarSeparator {}
          ToolbarButton {
            iconName: "arrow"
            tip: root.splitFocused ? "Up in split pane" : "Up one folder"
            usable: root.splitFocused
              ? root.splitDir !== "" && root._parentLocation(root.splitDir) !== ""
                && root._parentLocation(root.splitDir) !== root.splitDir
              : root.dir !== "" && root._parentLocation(root.dir) !== ""
                && root._parentLocation(root.dir) !== root.dir
            onClicked: root._goUp()
          }
          ToolbarButton {
            iconName: "home"
            tip: root.splitFocused ? "Home in split pane" : "Home"
            usable: root.splitFocused
              ? root.splitDir !== Paths.home : root.dir !== Paths.home
            middleClickable: true
            middleUsable: true
            onClicked: root._goHome()
            onMiddleClicked: root._openInNewTab(Paths.home, false)
          }
        }

        Item {
          id: pathsArea

          // The left cluster owns the space it needs; the path field starts
          // one gap after it. A fixed offset broke as soon as a separator and
          // four buttons outgrew it, which is what put the path field under
          // the Home button's edge.
          anchors.left: toolbarLeftRow.right
          anchors.leftMargin: Ui.m
          anchors.right: controls.left
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          height: 30

        Rectangle {
          id: pathBar
          objectName: "fileManagerPathBar"

          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          // One shared reveal drives both fields: the single field shrinks
          // while the right field grows from the same live edge, so the
          // transformation has no one-frame jump between the two layouts.
          width: Math.max(0, parent.width
            - root.splitReveal * (parent.width + 8) / 2)
          radius: RoundingPolicy.radius
          color: Ui.solid("background_0")
          // The search field slides in from the right; the bar owns the clip
          // so no frame of that travel spills into the neighbouring pane.
          clip: true
          border.width: 1
          border.color: root.searchOpen || pathBarHoverAny.hovered
            || (root.pathEditing && root.pathPane === "main")
            ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)
          Behavior on border.color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }
          Item {
            id: pathModeIcon
            visible: root.pathModeReveal > 0.001
            anchors.left: parent.left
            anchors.leftMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            width: 15 * root.pathModeReveal
            height: 15
            clip: true
            Icon {
              objectName: "fileManagerPathNetworkIcon"
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              size: 15
              name: root.trashOpen ? "trash" : root._remotePathIcon(root.dir)
              colorKey: root.trashOpen ? "accent" : "foreground_1"
              opacity: root.pathModeReveal
            }
          }
          HoverHandler { id: pathBarHoverAny }
          MouseArea {
            id: pathBarHover
            anchors.fill: parent
            enabled: !(root.pathEditing && root.pathPane === "main") && !root.searchOpen
            hoverEnabled: true
            cursorShape: Qt.ArrowCursor
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            onClicked: (mouse) => {
              if (mouse.button === Qt.RightButton) {
                root._openPathCopyMenu(root.dir, mapToItem(content, mouse.x, mouse.y))
                return
              }
              root._openPathEditor()
            }
          }
          Flickable {
            id: crumbFlick
            visible: !(root.pathEditing && root.pathPane === "main")
              && !(root.searchOpen && root.searchReveal >= 0.999)
            opacity: 1 - root.searchReveal
            transform: Translate { x: -8 * root.searchReveal }
            anchors.left: parent.left
            anchors.leftMargin: Ui.s + 17 * root.pathModeReveal
            anchors.right: pathSearchButton.left
            anchors.rightMargin: 2
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            contentWidth: crumbRow.implicitWidth
            contentHeight: height
            clip: true
            interactive: false
            boundsBehavior: Flickable.StopAtBounds
            onContentWidthChanged: crumbFlick.contentX = Math.max(0, contentWidth - width)
            onWidthChanged: {
              root._pathBarWidth = width
              crumbFlick.contentX = Math.max(0, contentWidth - width)
            }
            Component.onCompleted: root._pathBarWidth = width
            BreadcrumbStrip {
              id: crumbRow
              objectName: "fileManagerCrumbRow"
              height: crumbFlick.height
              fullPath: root._pathBarFullPath
              items: root.breadcrumbs
            }
            // Never shown: measures the full path so the field only collapses
            // when the real width cannot hold it. Disabled so its invisible
            // crumbs cannot take hover or clicks.
            BreadcrumbStrip {
              id: crumbMeasure
              width: 1
              height: 1
              opacity: 0
              enabled: false
              items: root._fullBreadcrumbs
              onImplicitWidthChanged: root._pathBarFullWidth = implicitWidth
            }
          }
          InputField {
            id: pathField
            visible: root.pathEditing && root.pathPane === "main"
            anchors.fill: parent
            anchors.margins: 1
            anchors.rightMargin: 30
            placeholder: "Type a path or network address"
            leadingIcon: root._isRemoteUri(root.pathDraft) ? "file-network" : "file-folder"
            fieldColor: Ui.solid("background_0")
            focusColor: "transparent"
            showBorder: false
            pathSegmentKeys: true
            fontSize: Ui.fontS
            clearable: false
            value: root.pathDraft
            onEdited: (text) => { root.pathDraft = text }
            onAccepted: root._acceptPath()
            onEscaped: root._closePathEditor()
          }
          InputField {
            id: searchField
            objectName: "fileManagerSearchField"
            // Open makes the field present at once; close keeps it alive
            // until the shared reveal has faded it out.
            visible: (root.searchOpen || root.searchReveal > 0.001)
              && !(root.pathEditing && root.pathPane === "main")
            opacity: root.searchReveal
            transform: Translate { x: 10 * (1 - root.searchReveal) }
            anchors.fill: parent
            anchors.margins: 1
            anchors.rightMargin: 30
            placeholder: (root.queryMode === "filter" ? "Filter in " : "Search in ")
              + (root.dir === "/" ? "this folder" : FilePickerModel.basename(root.dir))
            inputRole: root.queryMode === "filter" ? "filter" : "search"
            fieldColor: Ui.solid("background_0")
            focusColor: "transparent"
            showBorder: false
            fontSize: Ui.fontS
            clearable: true
            value: root.searchQuery
            onEdited: text => root._editQuery(text, false)
            onAccepted: root._runSearch()
            // Backspace in an empty search field is the way out of the mode:
            // closing restores the listing and hands it the keyboard. With
            // text present the key is the ordinary edit.
            onBackspaceEmpty: root._closeSearch(true)
            onEscaped: root._closeSearch(true)
            forwardNavigation: true
            onNavigationRequested: (key, modifiers) => root._searchNavKey(key, modifiers, false)
            onCleared: {
              root.searchQuery = ""
              root._runSearch()
            }
          }
          // One trailing slot carries the pane's query action. Search is the
          // resting state; the filter glyph appears only while that pane is
          // actually filtering, and the slot never changes width, so the field
          // and breadcrumbs do not move when the mode switches.
          IconButton {
            id: pathSearchButton
            objectName: "fileManagerPathSearchButton"
            anchors.right: parent.right
            anchors.rightMargin: 4
            anchors.verticalCenter: parent.verticalCenter
            slotSize: 24
            iconSize: 13
            flat: true
            name: root.searchOpen && root.queryMode === "filter" ? "filter" : "search"
            tipText: root.searchOpen && root.queryMode === "filter" ? "Close filter"
              : root.searchOpen ? "Close search" : "Search this folder"
            onClicked: {
              root._focusPane("main")
              root._toggleSearch(root.searchOpen && root.queryMode === "filter"
                ? "filter" : "search")
            }
          }
        }

        Rectangle {
          id: splitPathBar
          objectName: "fileManagerSplitPathBar"

          // Stay alive through the closing animation: the split field has to
          // collapse with the single field instead of vanishing in one frame.
          visible: root.splitReveal > 0.001
          anchors.left: pathBar.right
          anchors.leftMargin: 8
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          radius: RoundingPolicy.radius
          color: Ui.solid("background_0")
          clip: true
          border.width: 1
          border.color: root.splitSearchOpen || splitPathBarHoverAny.hovered
            || (root.pathEditing && root.pathPane === "split")
            ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.18)
          Behavior on border.color {
            enabled: MotionPolicy.enabled
            ColorAnim {}
          }
          Icon {
            objectName: "fileManagerSplitPathNetworkIcon"
            visible: root._isRemoteUri(root.splitDir)
            anchors.left: parent.left
            anchors.leftMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            size: 15
            name: root._remotePathIcon(root.splitDir)
            colorKey: "foreground_1"
          }
          HoverHandler { id: splitPathBarHoverAny }
          MouseArea {
            id: splitPathBarHover
            anchors.fill: parent
            enabled: !(root.pathEditing && root.pathPane === "split") && !root.splitSearchOpen
            hoverEnabled: true
            cursorShape: Qt.ArrowCursor
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            onClicked: (mouse) => {
              if (mouse.button === Qt.RightButton) {
                root._openPathCopyMenu(root.splitDir, mapToItem(content, mouse.x, mouse.y))
                return
              }
              root._openPathEditor("split")
            }
          }
          Flickable {
            id: splitCrumbFlick
            visible: !(root.pathEditing && root.pathPane === "split")
              && !(root.splitSearchOpen && root.splitSearchReveal >= 0.999)
            opacity: 1 - root.splitSearchReveal
            transform: Translate { x: -8 * root.splitSearchReveal }
            anchors.left: parent.left
            anchors.leftMargin: root._isRemoteUri(root.splitDir) ? 25 : Ui.s
            anchors.right: splitPathSearchButton.left
            anchors.rightMargin: 2
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            contentWidth: splitCrumbRow.implicitWidth
            contentHeight: height
            clip: true
            interactive: false
            boundsBehavior: Flickable.StopAtBounds
            onContentWidthChanged: splitCrumbFlick.contentX = Math.max(0,
              contentWidth - width)
            onWidthChanged: {
              root._splitPathBarWidth = width
              splitCrumbFlick.contentX = Math.max(0, contentWidth - width)
            }
            Component.onCompleted: root._splitPathBarWidth = width
            BreadcrumbStrip {
              id: splitCrumbRow
              objectName: "fileManagerSplitCrumbRow"
              height: splitCrumbFlick.height
              pane: "split"
              fullPath: root._splitPathBarFullPath
              items: root.splitBreadcrumbs
            }
            // Same measurement pair as the single pane, so a split path that
            // fits its half of the bar is not collapsed either.
            BreadcrumbStrip {
              id: splitCrumbMeasure
              width: 1
              height: 1
              opacity: 0
              enabled: false
              pane: "split"
              items: root._splitFullBreadcrumbs
              onImplicitWidthChanged: root._splitPathBarFullWidth = implicitWidth
            }
          }
          InputField {
            id: splitPathField
            objectName: "fileManagerSplitPathField"
            visible: root.pathEditing && root.pathPane === "split"
            anchors.fill: parent
            anchors.margins: 1
            anchors.rightMargin: 30
            placeholder: "Type a path or network address"
            leadingIcon: root._isRemoteUri(root.pathDraft) ? "file-network" : "file-folder"
            fieldColor: Ui.solid("background_0")
            focusColor: "transparent"
            showBorder: false
            pathSegmentKeys: true
            fontSize: Ui.fontS
            clearable: false
            value: root.pathDraft
            onEdited: (text) => { root.pathDraft = text }
            onAccepted: root._acceptPath()
            onEscaped: root._closePathEditor()
          }
          InputField {
            id: splitSearchField
            objectName: "fileManagerSplitSearchField"
            visible: (root.splitSearchOpen || root.splitSearchReveal > 0.001)
              && !(root.pathEditing && root.pathPane === "split")
            opacity: root.splitSearchReveal
            transform: Translate { x: 10 * (1 - root.splitSearchReveal) }
            anchors.fill: parent
            anchors.margins: 1
            anchors.rightMargin: 30
            placeholder: (root.splitQueryMode === "filter" ? "Filter in " : "Search in ")
              + (root.splitDir === "/" ? "this folder" : FilePickerModel.basename(root.splitDir))
            inputRole: root.splitQueryMode === "filter" ? "filter" : "search"
            fieldColor: Ui.solid("background_0")
            focusColor: "transparent"
            showBorder: false
            fontSize: Ui.fontS
            clearable: true
            value: root.splitSearchQuery
            onEdited: text => root._editQuery(text, true)
            onAccepted: root._runSearch("split")
            onBackspaceEmpty: root._closeSplitSearch(true)
            onEscaped: root._closeSplitSearch(true)
            forwardNavigation: true
            onNavigationRequested: (key, modifiers) => root._searchNavKey(key, modifiers, true)
            onCleared: {
              root.splitSearchQuery = ""
              root._runSearch("split")
            }
          }
          IconButton {
            id: splitPathSearchButton
            objectName: "fileManagerSplitPathSearchButton"
            anchors.right: parent.right
            anchors.rightMargin: 4
            anchors.verticalCenter: parent.verticalCenter
            slotSize: 24
            iconSize: 13
            flat: true
            name: root.splitSearchOpen && root.splitQueryMode === "filter"
              ? "filter" : "search"
            tipText: root.splitSearchOpen && root.splitQueryMode === "filter"
              ? "Close filter" : root.splitSearchOpen ? "Close search"
              : "Search this folder"
            onClicked: {
              root._focusPane("split")
              root._toggleSearch(root.splitSearchOpen && root.splitQueryMode === "filter"
                ? "filter" : "search")
            }
          }
        }
        }

        Row {
          id: controls

          anchors.right: parent.right
          // Every button carries its own trailing gap so a collapsing action
          // takes that gap with it instead of leaving a Row spacing hole.
          anchors.rightMargin: Ui.m - 3
          anchors.verticalCenter: parent.verticalCenter
          spacing: 0
          ToolbarButton {
            objectName: "fileManagerTrashRestoreButton"
            present: root.trashOpen && root.selectedCount > 0
            iconName: "rotate-ccw"
            tip: "Restore selected items"
            onClicked: root._restoreSelection()
          }
          ToolbarButton {
            objectName: "fileManagerTrashEmptyButton"
            present: root.trashOpen
            usable: root.trashHasItems
            iconName: "trash"
            tip: root.trashHasItems ? "Empty the Trash" : "The Trash is empty"
            danger: true
            onClicked: root._confirmEmptyTrash()
          }
          ToolbarSeparator { groupEmpty: !root.trashOpen }
          ToolbarButton {
            objectName: "fileManagerSplitToggle"
            iconName: "split-mode"
            tip: root.splitOpen ? "Close split view" : "Split view"
            active: root.splitOpen
            usable: root.splitOpen || !root.trashOpen
            onClicked: root._toggleSplitView()
          }
          ToolbarButton {
            objectName: "fileManagerViewModeButton"
            iconName: root._viewIcon(root.focusViewMode)
            tip: root.focusSearchActive ? "Close search to change the view"
              : "View: " + root._viewLabel(root.focusViewMode)
            usable: !root.focusSearchActive
            onClicked: root._cycleView(1)
            onAlternateClicked: root._cycleView(-1)
          }
          ToolbarSeparator {}
          ToolbarButton {
            id: sortButton
            iconName: "sort"
            tip: "Sort: " + root._sortKeyLabel(root.focusSortKey)
            onClicked: root._openSortMenu()
          }
          ToolbarSeparator {}
          ToolbarButton {
            objectName: "fileManagerSettingsButton"
            iconName: "settings-general"
            tip: "Settings"
            active: root.settingsOpen
            onClicked: root.settingsOpen ? root._closeSettings() : root._openSettings()
          }
        }
      }

      Divider {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: header.bottom
      }

      // A pane-local warning, reused by the main and split file views. Each
      // pane shows it only while that pane's active tab is elevated.
      component RootWarningBanner: Rectangle {
        id: banner

        property string bannerName: "fileManagerRootBanner"
        property string iconName: "fileManagerRootIcon"
        property string labelName: "fileManagerRootLabel"
        property string exitName: "fileManagerRootExit"
        signal exitRequested()

        objectName: banner.bannerName
        visible: height > 0.5
        clip: true
        color: Ui.tint("red", 0.12)
        z: 3

        Behavior on height {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        Row {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: Ui.m
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          height: 20
          spacing: Ui.s
          Item {
            width: 13
            height: 20
            Icon {
              objectName: banner.iconName
              anchors.centerIn: parent
              size: 13
              name: "lock"
              colorKey: "red"
            }
          }
          Text {
            id: rootLabel
            objectName: banner.labelName
            height: 20
            verticalAlignment: Text.AlignVCenter
            width: Math.min(implicitWidth, Math.max(0, parent.width - 13
              - exitRoot.width - parent.spacing * 3))
            text: "Root mode is active. Be careful with your actions!"
            color: Ui.tint("foreground_1", 0.78)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
          Item {
            width: Math.max(0, parent.width - 13 - rootLabel.width
              - exitRoot.width - parent.spacing * 3)
            height: 20
          }
          Button {
            id: exitRoot
            objectName: banner.exitName
            height: 20
            variant: "outline"
            danger: true
            label: "Exit"
            onClicked: banner.exitRequested()
          }
        }
      }

      // --------------------------------------------------------- root banner
      // Root mode is a tab state, so its banner lives inside the pane that
      // owns it and sits below the tab strip, not above both panes.
      RootWarningBanner {
        id: rootStrip

        x: root.sidebarLayoutWidth
        width: root.mainPaneWidth
        anchors.top: tabStrip.bottom
        anchors.topMargin: root.rootBrowseActive ? 2 : 0
        height: root.rootBrowseActive ? 28 : 0
        onExitRequested: root._exitRootBrowse("main")
      }

      // ------------------------------------------------------------- tab strip
      PaneTabBar {
        id: tabStrip
        objectName: "fileManagerTabs"

        namePrefix: "fileManagerTab"
        pane: "main"
        focused: root.splitOpen && root.activePane !== "split"
        dropTabId: root._dragTabPane === "main" ? root._dragTabId : ""
        x: root.sidebarLayoutWidth
        width: root.mainPaneWidth
        anchors.top: header.bottom
        height: 36 * Math.max(root.mainTabsReveal, root.splitReveal)
        visible: height > 0.5
        z: 3
        tabRows: root.tabs
        currentId: root.activeTabId
        onActivated: root._activateTab(id)
        onClosed: root._closeTab(id)
        onAdded: root._newTab(root.trashOpen ? "trash:" : root.dir, true)

      }

      // --------------------------------------------------------------- body
      Item {
        id: body
        objectName: "fileManagerBody"

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: header.bottom
        anchors.bottom: statusBar.top
        // Compact panels are translated outside the body; clipping the body
        // keeps the exit and any overlay reveal from painting past the window
        // edge. The clip also stays on through the exit transition.
        clip: root.compactReveal > 0.001 || root.compactLayout

        Rectangle {
          id: sidebar
          objectName: "fileManagerSidebar"

          anchors.left: parent.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: root.sidebarWidth
          visible: root.sidebarLayoutWidth > 0.5 || sidebarPanelReveal.reveal > 0.001
          z: root.compactLayout || root.compactReveal > 0.001 ? 40 : 0
          clip: true
          color: Ui.solid("background_1")
          opacity: root.compactLayout
            ? Math.max(sidebarPanelReveal.reveal,
              root.sidebarLayoutWidth / Math.max(1, root.sidebarWidth)) : 1
          // Entering compact slides the docked panel out while the file view
          // takes its space; in the settled compact state the same transform
          // hides it until the hover reveal opens it. Leaving compact reverses
          // the same expression, so an interrupted resize has one geometry.
          transform: Translate { x: sidebarPanelReveal.panelX }
          HoverHandler {
            id: sidebarPanelHover
            onHoveredChanged: sidebarPanelReveal.panelHovered = hovered
          }
          // While the compact overlay is open the panel owns the wheel, even
          // when its own column has nothing left to scroll: without this the
          // listing underneath jumped whenever the pointer happened to rest
          // on a non-scrolling part of the panel.
          WheelHandler {
            enabled: root.compactLayout && sidebarPanelReveal.overlayOpen
            onWheel: (wheel) => wheel.accepted = true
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
                objectName: "fileManagerPlaces"
                width: parent.width
                readonly property bool shown: root.prefs.sidebarPlaces !== false
                // Content growth does not animate; only the fold does. That
                // keeps a startup bookmark load from sliding the section in.
                property real fold: shown ? 1 : 0
                height: placesColumn.implicitHeight * fold
                clip: true
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }

                Column {
                  id: placesColumn
                  width: parent.width
                  spacing: 1
                  FileSidebarHeader { text: "PLACES" }
                  Repeater {
                    model: root.places
                    delegate: SidebarRow {
                      required property var modelData
                      rowRole: "fileManagerPlaceRow"
                      iconName: modelData.icon
                      label: modelData.label
                      path: modelData.path
                      active: !root.focusTrashOpen && root.focusDir === modelData.path
                      usable: true
                      onActivated: root._openLocation(modelData.path, true)
                      onMiddleClicked: root._openInNewTab(modelData.path, false)
                      onContextMenu: (point) => root._openPlaceMenu(modelData, point)
                    }
                  }
                  SidebarRow {
                    iconName: "trash"
                    label: "Trash"
                    path: "trash:"
                    // The glyph dims while the Trash holds nothing and comes
                    // back to full ink with its first item. The state comes
                    // from the backend inventory, so it is already correct on
                    // the first frame after launch.
                    iconOpacity: root.controller.app.trashEmpty ? 0.7 : 1
                    active: root.focusTrashOpen
                    onActivated: root._openTrash(true)
                    onContextMenu: (point) => root._openTrashMenu(point)
                  }
                  Item { width: parent.width; height: 4 }
                }
              }

              Rectangle {
                id: bookmarksSection
                objectName: "fileManagerBookmarks"
                readonly property bool shown: root.prefs.sidebarBookmarks !== false
                width: parent.width
                property real fold: shown ? 1 : 0
                height: (bookmarkHeader.height + bookmarkColumn.height) * fold
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }
                radius: RoundingPolicy.radius
                // The insertion line is the whole drop cue. Filling or
                // outlining the section made the drag feel heavier than the
                // single row it was about.
                color: "transparent"
                border.width: 0
                clip: true

                FileSidebarHeader {
                  id: bookmarkHeader
                  text: "BOOKMARKS"
                }

                Item {
                  id: bookmarkListHost
                  objectName: "fileManagerBookmarkList"
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.top: bookmarkHeader.bottom
                  anchors.bottom: parent.bottom
                  clip: true

                  BookmarkColumn {
                    id: bookmarkColumn
                    objectName: "fileManagerBookmarkColumn"
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.top: parent.top
                    rows: root.bookmarkedRows
                    onMoved: (from, to) => root._moveBookmark(from, to)
                  }
                }

                Rectangle {
                  objectName: "fileManagerBookmarkDropLine"
                  visible: root._bookmarkDragHot && root._bookmarkDropLineY >= 0
                  x: 1
                  width: parent.width - 2
                  y: root._bookmarkDropLineY
                  height: 2
                  radius: 1
                  color: Ui.solid("accent")
                  z: 12
                }

              }

              Item {
                id: networksSection
                objectName: "fileManagerNetworks"
                readonly property bool shown: root.prefs.sidebarNetworks !== false
                width: parent.width
                property real fold: shown ? 1 : 0
                height: networksColumn.height * fold
                clip: true
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }

                                  Column {
                    id: networksColumn
                    width: parent.width
                    // The same rhythm as the Disks column: 36px rows separated
                    // by two pixels, with the usage meter inside the row.
                    spacing: 2

                  Item {
                    id: networksHeader
                    objectName: "fileManagerNetworksHeader"
                    width: parent.width
                    height: 36
                    Row {
                      anchors.left: parent.left
                      anchors.leftMargin: Ui.s
                      anchors.verticalCenter: parent.verticalCenter
                      spacing: 7
                      Item {
                        id: networksTitleSwap
                        anchors.verticalCenter: parent.verticalCenter
                        width: Math.max(networksCapsTitle.implicitWidth,
                          networksActionTitle.implicitWidth)
                        height: Math.max(networksCapsTitle.implicitHeight,
                          networksActionTitle.implicitHeight)
                        Behavior on width {
                          enabled: MotionPolicy.enabled
                          NumberAnimation { duration: Ui.fastMs }
                        }
                        Text {
                          id: networksCapsTitle
                          objectName: "fileManagerNetworksLabel"
                          anchors.verticalCenter: parent.verticalCenter
                          text: "NETWORKS"
                          color: Ui.solid("foreground_1")
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          font.bold: true
                          font.letterSpacing: 1.2
                          textFormat: Text.PlainText
                          opacity: (networksHeaderHover.containsMouse
                            && root.networkAvailable ? 0 : 1)
                            * (root.networkLoaded && !root.networkAvailable ? 0.38 : 0.6)
                          Behavior on opacity {
                            enabled: MotionPolicy.enabled
                            NumberAnimation { duration: Ui.fastMs }
                          }
                        }
                        Text {
                          id: networksActionTitle
                          objectName: "fileManagerNetworksAction"
                          anchors.verticalCenter: parent.verticalCenter
                          text: "Add network drive"
                          color: Ui.solid("accent")
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          font.bold: false
                          font.letterSpacing: 0
                          textFormat: Text.PlainText
                          opacity: networksHeaderHover.containsMouse
                            && root.networkAvailable ? 1 : 0
                          Behavior on opacity {
                            enabled: MotionPolicy.enabled
                            NumberAnimation { duration: Ui.fastMs }
                          }
                        }
                      }
                    }
                    MouseArea {
                      id: networksHeaderHover
                      objectName: "fileManagerNetworksAdd"
                      anchors.fill: parent
                      enabled: !root.modalActive
                      hoverEnabled: true
                      acceptedButtons: Qt.LeftButton
                      cursorShape: root.networkAvailable
                        ? Qt.ArrowCursor : Qt.ForbiddenCursor
                      onWheel: (wheel) => wheel.accepted = false
                      onClicked: root._openNetworkAdd()
                    }
                  }

                  Repeater {
                    model: root.networkRows
                    delegate: SidebarRow {
                      required property var modelData
                      rowRole: "fileManagerNetworkRow"
                      iconName: root._networkRowIcon(modelData)
                      label: String(modelData.label ?? "")
                      path: String(modelData.uri ?? "")
                      tipSide: "top"
                      // Mount state is the styling's only source: the name
                      // turns italic while connected and back when the mount
                      // disappears, without a separate state copy.
                      italic: modelData.mounted === true
                      rowHeight: 36
                      usageRatio: root._networkUsageRatio(modelData)
                      usable: root.networkAvailable
                      active: root._networkUriKey(root.focusDir)
                        === root._networkUriKey(modelData.uri)
                      tip: String(modelData.uri ?? "")
                      tipLines: [{
                        icon: "link",
                        text: modelData.mounted === true ? "Connected" : "Click to connect"
                      }, {
                        // The same glyph as the dialog's address field.
                        icon: "file-network",
                        text: root._networkScheme(modelData.uri).toUpperCase()
                      }]
                      onActivated: root._activateNetwork(modelData)
                      onMiddleClicked: if (root.networkAvailable)
                        root._openInNewTab(modelData.uri, false)
                      onContextMenu: (point) => root._openNetworkMenu(modelData, point)
                    }
                  }

                  Item {
                    id: networksPlaceholderSlot
                    // Shown while the inventory is unknown and when it is
                    // known to be empty. The same slot and height in both
                    // states means nothing appears or moves after the reply.
                    visible: root.networkNoticeVisible
                    width: parent.width
                    height: networksPlaceholder.height

                    SidebarRow {
                      id: networksPlaceholder
                      objectName: "fileManagerNetworkEmpty"
                      width: parent.width
                      height: 30
                      rowRole: "fileManagerNetworkEmpty"
                      iconName: "ghost"
                      label: root.networkNoticeLabel
                      usable: false
                      muted: true
                    }
                  }
                }
              }

              Item {
                id: disksSection
                objectName: "fileManagerDisks"
                width: parent.width
                readonly property bool shown: root.prefs.sidebarDisks !== false
                property real fold: shown ? 1 : 0
                height: disksColumn.implicitHeight * fold
                clip: true
                opacity: fold
                Behavior on fold {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }

                Column {
                  id: disksColumn
                  width: parent.width
                  spacing: 1
                  FileSidebarHeader {
                    objectName: "fileManagerDevicesHeader"
                    text: "DISKS"
                    hostItem: content
                    suppressed: root.modalActive
                    onContextMenu: (point) => root._openDeviceHeaderMenu(point)
                  }
                  DeviceColumn {
                    devices: root.fixedDevices
                    onMoved: (from, to) => root._moveDevice(root.fixedDevices, from, to)
                  }
                  // One presence value folds the header and its rows together.
                  // Showing and hiding therefore use the same geometry: rows
                  // collapse first (the shared SidebarReorderColumn), then the
                  // section height follows, and a reveal grows it back instead
                  // of flipping `visible` in a single frame.
                  Item {
                    id: removableSection
                    objectName: "fileManagerRemovableDisks"
                    width: parent.width
                    readonly property bool populated: root.removableDevices.length > 0
                    property real presence: populated ? 1 : 0
                    // Population at launch is a direct layout, not a movement.
                    property bool _settled: root._placesLoaded
                    height: removableColumnBox.implicitHeight * presence
                    opacity: presence
                    clip: true
                    visible: presence > 0.001
                    Behavior on presence {
                      enabled: MotionPolicy.enabled && removableSection._settled
                      NumberAnimation {
                        duration: Ui.normalMs
                        easing.type: Easing.OutCubic
                      }
                    }

                    Column {
                      id: removableColumnBox
                      width: parent.width
                      spacing: 1
                      FileSidebarHeader {
                        text: "REMOVABLE DISKS"
                        headerHeight: 40
                      }
                      DeviceColumn {
                        id: removableColumn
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
          objectName: "fileManagerSidebarBorder"
          x: root.sidebarRightEdge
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
          visible: root.sidebarDocked && sidebar.visible
        }

        Rectangle {
          id: sidebarResizer
          objectName: "fileManagerSidebarResizer"

          x: root.sidebarRightEdge - width / 2
          width: 10
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: sidebar.z + 20
          visible: root.sidebarDocked && sidebar.visible
          color: "transparent"
          MouseArea {
            id: resizerHover
            anchors.fill: parent
            enabled: !root.modalActive
            hoverEnabled: !root.modalActive
            acceptedButtons: Qt.LeftButton
            preventStealing: true
            cursorShape: Qt.SplitHCursor
            onPressed: (mouse) => {
              root._sidebarResizePressed = true
              root._resizeSceneX = mapToItem(content, mouse.x, 0).x
              root._resizeStartWidth = sidebar.width
            }
            onPositionChanged: (mouse) => {
              if (!pressed) return
              const x = mapToItem(content, mouse.x, 0).x
              root._resizeSidebar(root._resizeStartWidth + x - root._resizeSceneX)
            }
            onReleased: {
              root._sidebarResizePressed = false
              root._commitSidebarWidth()
            }
            onCanceled: root._sidebarResizePressed = false
          }

        }

        // The scrollbar is a sibling of the resizer, not a child of the
        // sidebar: z only orders siblings, so inside the clipped panel the
        // resizer still won the last three pixels and a scrollbar drag
        // started a resize. Sitting here puts the thumb above the handle,
        // exactly like the split pane's scrollbars.
        Item {
          objectName: "fileManagerSidebarScrollArea"
          x: root.sidebarRightEdge - 4
          anchors.top: parent.top
          anchors.topMargin: Ui.s
          anchors.bottom: parent.bottom
          anchors.bottomMargin: Ui.s
          width: 3
          z: sidebar.z + 21
          visible: (root.sidebarDocked || sidebarPanelReveal.overlayOpen)
            && sidebar.visible && sideFlick.contentHeight > sideFlick.height
          ScrollBar {
            objectName: "fileManagerSidebarScroll"
            anchors.fill: parent
            flickable: sideFlick
            thickness: 3
            restingOpacity: 0.35
          }
        }

        Rectangle {
          id: listingArea
          objectName: "fileManagerListing"

          x: root.sidebarLayoutWidth
          width: root.mainPaneWidth
          anchors.top: parent.top
          anchors.topMargin: rootStrip.height + tabStrip.height
            + (root.rootBrowseActive ? 2 : 0)
          anchors.bottom: parent.bottom
          color: Ui.solid("background_0")
          clip: true
          Rectangle {
            objectName: "fileManagerMainDropHighlight"
            anchors.fill: parent
            z: 3
            visible: root._dragActive && root._dragDropPane === "main"
            // The pane wash yields to the folder under the pointer: the row
            // highlight is the more specific destination of the same move.
            opacity: root._dragDropFolder !== "" ? 0 : 1
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
            color: Ui.tint("accent", 0.06)
            border.width: 1
            border.color: Ui.tint("accent", 0.55)
            radius: 0
          }
          MouseArea {
            anchors.fill: parent
            onClicked: {
              if (root.renamingPath !== "") root._cancelRename()
              else root._focusView()
            }
          }

          // The header is one clipped band. It takes its final height on the
          // frame the pane becomes a details pane, so a view-mode switch paints
          // the headers and the listing in place instead of sliding them in.
          Item {
            id: detailsHeader
            objectName: "fileManagerDetailsHeader"

            visible: root.detailsActive
            x: root.leftMargin - listView.contentX
            anchors.top: parent.top
            width: root.tableWidth - 2 * Ui.s
            height: root.detailsActive ? root.rowHeight : 0
            clip: true
            z: 4
            Row {
              y: 0
              width: parent.width
              height: root.rowHeight
              spacing: Ui.s
              Item {
                width: root.rowIconSize + root.treeChevronSlotWidth
                height: root.rowIconSize
                anchors.verticalCenter: parent.verticalCenter
              }
              ColumnHeader {
                objectName: "fileManagerNameHeader"
                label: "Name"
                key: "name"
                colWidth: root.nameColumnWidth
                resizable: true
              }
              Repeater {
                model: root.visibleDetailColumns
                delegate: ColumnHeader {
                  required property var modelData
                  label: modelData.label
                  key: modelData.key
                  colWidth: root._detailColumnWidth(modelData.key)
                  alignRight: modelData.alignRight
                  sortable: modelData.sortable !== false
                  resizable: true
                  reorderable: true
                }
              }
            }
          }

          MouseArea {
            id: rubberBand
            objectName: "fileManagerRubberBand"

            anchors.fill: parent
            z: 2
            enabled: root.renamingPath === ""
            acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
            preventStealing: true
            property int selectionPressIndex: -1
            property bool selectionPressOnSelected: false
            property int selectionPressModifiers: 0
            onPressed: (mouse) => {
              root._dismissClickPending = false
              const header = root._groupHeaderAt(mouse.x, mouse.y, false, rubberBand)
              if (header !== null) {
                root._focusPane("main")
                if (root._queryFieldFocused()) root._focusView()
                return
              }
              if (mouse.button !== Qt.LeftButton) return
              root._focusPane("main")
              if (root._queryFieldFocused()) root._focusView()
              root._dragReset()
              const chevronHit = root._treeChevronHit(mouse.x, mouse.y, false)
              if (chevronHit !== null && chevronHit.chevron
                  && chevronHit.row?.isDir === true) {
                const chevronPath = String(chevronHit.row.path ?? "")
                const now = Date.now()
                if (root._chevronPath === chevronPath && now - root._chevronAt < 260) {
                  root._chevronPath = ""
                  root._chevronAt = 0
                  return
                }
                root._chevronPath = chevronPath
                root._chevronAt = now
                root._toggleTreeRow(chevronHit.row, false)
                return
              }
              const index = root._rowIndexAt(mouse.x, mouse.y)
              if (index === null || index === -2) return
              if (index >= 0) {
                const row = root._hitRow(index, false)
                if (!row) return
                const already = root._selectedLookup[root._rowIdentity(row)] === true
                const additive = (mouse.modifiers
                  & (Qt.ControlModifier | Qt.ShiftModifier)) !== 0
                rubberBand.selectionPressIndex = index
                rubberBand.selectionPressOnSelected = already
                rubberBand.selectionPressModifiers = mouse.modifiers
                if (!already || additive)
                  root._selectHitIndex(index, false, mouse.modifiers, false)
                if (root._dragCanStart("main")) {
                  root._dragCandidatePaths = root._dragPathsForPane("main", index)
                  root._dragSourcePane = "main"
                  root._dragPressX = mouse.x
                  root._dragPressY = mouse.y
                }
                return
              }
              if (root.detailsActive && mouse.y < detailsHeader.height) return
              root._rubberBegin(mouse.x, mouse.y)
            }
            onClicked: (mouse) => {
              root._focusPane("main")
              const header = root._groupHeaderAt(mouse.x, mouse.y, false, rubberBand)
              if (header !== null) {
                if (mouse.button === Qt.LeftButton) {
                  root._focusView()
                  root._toggleGroupCollapsed(false, String(header.groupId ?? ""))
                } else if (mouse.button === Qt.RightButton) {
                  root._focusView()
                  root._openEmptyMenu(mapToItem(content, mouse.x, mouse.y))
                }
                return
              }
              const index = root._rowIndexAt(mouse.x, mouse.y)
              if (index === null) return
              const hitRow = index >= 0 ? root._hitRow(index, false) : null
              if (mouse.button === Qt.MiddleButton) {
                if (hitRow !== null && hitRow.isDir === true && !root.trashOpen) {
                  if (root._denyRestrictedFolder(hitRow)) return
                  root._openInNewTab(hitRow.path, false)
                }
                return
              }
              if (mouse.button !== Qt.RightButton) return
              root._focusPane("main")
              root._focusView()
              if (index >= 0 && hitRow !== null) {
                root._openRowMenu(hitRow, mapToItem(content, mouse.x, mouse.y))
                return
              }
              if (index === -2) {
                root._openEmptyMenu(mapToItem(content, mouse.x, mouse.y))
                return
              }
              if (root.detailsActive && mouse.y < detailsHeader.height) return
              root._openEmptyMenu(mapToItem(content, mouse.x, mouse.y))
            }
            onPositionChanged: (mouse) => {
              if (root._updateFileDrag(rubberBand, mouse)) return
              root._rubberMove(mouse.x, mouse.y)
            }
            onReleased: (mouse) => {
              if (root._dragActive) {
                if (root._bookmarkDragHot && root._dragPath !== "")
                  root._addBookmark(root._dragPath, root._bookmarkDropIndex)
                else
                  root._dropOnOtherPane(mouse.modifiers)
                root._dragReset()
                root._rubberEnd()
                return
              }
              // A plain click on one member of a multi-selection keeps the
              // whole group only until release. Delaying the collapse lets a
              // press that turns into a group drag keep every dragged path.
              if (mouse.button === Qt.LeftButton
                  && root._groupHeaderAt(mouse.x, mouse.y, false, rubberBand) === null
                  && rubberBand.selectionPressOnSelected
                  && (rubberBand.selectionPressModifiers
                    & (Qt.ControlModifier | Qt.ShiftModifier)) === 0
                  && root.selectedPaths.length > 1
                  && root._rowIndexAt(mouse.x, mouse.y)
                    === rubberBand.selectionPressIndex) {
                root._collapseSelectionTo(rubberBand.selectionPressIndex)
              }
              root._dragReset()
              root._rubberEnd()
            }
            onCanceled: {
              root._dragReset()
              root._rubberEnd()
            }
            onWheel: (wheel) => {
              if ((wheel.modifiers & Qt.ControlModifier) !== 0) {
                root._zoomWheel(wheel, "main")
                wheel.accepted = true
              } else {
                // MouseArea wheel auto-accepts by default; de-accept
                // explicitly so plain wheel reaches mainWheelBoost.
                wheel.accepted = false
              }
            }
            onDoubleClicked: (mouse) => {
              if (mouse.button !== Qt.LeftButton) return
              if (root._dismissClickPending) {
                root._dismissClickPending = false
                return
              }
              if (root._groupHeaderAt(mouse.x, mouse.y, false, rubberBand) !== null)
                return
              const index = root._rowIndexAt(mouse.x, mouse.y)
              if (index === null || index === -2) return
              if (index < 0) {
                if (!root.detailsActive || mouse.y >= detailsHeader.height)
                  root._runEmptyDoubleClick("main")
                return
              }
              const row = root._hitRow(index, false)
              if (!row) return
              const chevronHit = root._treeChevronHit(mouse.x, mouse.y, false)
              if (chevronHit !== null && chevronHit.chevron) return
              if (root.treeActive && row.isDir === true) {
                root._toggleTreeRow(row, false)
                return
              }
              root._activateRow(row)
            }
          }

          Rectangle {
            objectName: "fileManagerRubberBandRect"
            // End the fade before the item goes away. With motion off the
            // opacity lands at zero on the same frame, so release is still
            // immediate for reduced-motion users.
            visible: root._rubberActive || opacity > 0.001
            opacity: root._rubberActive ? 1 : 0
            z: 5
            x: Math.min(root._rubberStartX, root._rubberX)
            y: Math.min(root._rubberStartY, root._rubberY)
            width: Math.abs(root._rubberX - root._rubberStartX)
            height: Math.abs(root._rubberY - root._rubberStartY)
            color: Ui.tint("accent", 0.1)
            border.width: 1
            border.color: Ui.tint("accent", 0.55)
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }

          // The striped table continues below the last row. Rows paint their
          // own stripe, so this layer only fills the empty tail with the same
          // alternation, keeping the row index that would sit there.
          Item {
            id: zebraTail
            objectName: "fileManagerZebraTail"
            readonly property real tailY: listView.originY
              + listView.contentHeight - listView.contentY
            readonly property int baseRow: {
              if (root.treeActive || root._treeModeClosing) {
                const rows = root._viewModelRows
                if (rows.length === 0) return 0
                const last = Number(rows[rows.length - 1]?.stripe ?? 0)
                return last === 1 ? 0 : 1
              }
              return Math.round(listView.contentHeight / root.rowHeight)
            }
            visible: root.detailsActive
              && (root.mainGroupKey === "none" || root.treeActive)
              && tailY > -0.5 && tailY < listView.height - 0.5
            x: listView.x
            y: listView.y + Math.max(0, tailY)
            width: listView.width
            height: Math.max(0, listView.height - Math.max(0, tailY))
            clip: true
            Repeater {
              model: Math.max(0, Math.ceil(listView.height / root.rowHeight) + 2)
              Rectangle {
                required property int index
                width: zebraTail.width
                height: root.rowHeight
                y: index * root.rowHeight
                color: (zebraTail.baseRow + index) % 2 === 1
                  ? Ui.tint("foreground_1", 0.035) : "transparent"
              }
            }
          }

          ListView {
            id: listView
            objectName: "fileManagerList"

            Component.onCompleted: root.listViewRef = listView
            onContentHeightChanged: {
              root._clampScroll()
              root._treeEnsureLoadedSoon(false)
            }
            onContentWidthChanged: root._clampScroll()
            onContentYChanged: {
              if (contentY < originY
                  || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
                root._clampScroll()
              root._treeEnsureLoadedSoon(false)
            }
            onContentXChanged: if (contentX < 0
              || contentX > Math.max(0, contentWidth - width) + 0.5)
              root._clampScroll()
            onHeightChanged: {
              root._clampScroll()
              root._treeEnsureLoadedSoon(false)
            }
            onWidthChanged: root._clampScroll()
            onVisibleChanged: if (visible) root._scheduleDetailsRelayout(false)
            visible: root._viewVisible("details", "main")
            opacity: root._viewOpacity("details", "main")
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: detailsHeader.visible ? detailsHeader.bottom : parent.top
            anchors.bottom: parent.bottom
            anchors.leftMargin: root.leftMargin
            anchors.rightMargin: root.rightMargin
            anchors.topMargin: detailsHeader.visible ? 0 : Ui.s
            anchors.bottomMargin: Ui.s
            clip: true
            model: root.viewModel
            reuseItems: true
            boundsBehavior: Flickable.StopAtBounds
            interactive: false
            flickableDirection: Flickable.HorizontalAndVerticalFlick
            contentWidth: Math.max(width, root.rowWidth)
            section.property: "section"
            section.criteria: ViewSection.FullString
            section.delegate: Component {
              DetailsGroupHeader {
                owningView: listView
              }
            }
            add: GroupAddTransition {}
            remove: GroupRemoveTransition {}
            displaced: GroupDisplacedTransition {}
            delegate: DetailsSlot {}
          }

          // Conventional list: each row is a small icon and its name, filled
          // down the current column and then into the next one. No header and
          // no per-item column strip; the only overflow is horizontal.
          GridView {
            id: compactList
            objectName: "fileManagerCompactList"

            Component.onCompleted: root.compactListViewRef = compactList
            onContentHeightChanged: root._clampScroll()
            onContentWidthChanged: root._clampScroll()
            onContentYChanged: if (contentY < originY
              || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
              root._clampScroll()
            onContentXChanged: if (contentX < 0
              || contentX > Math.max(0, contentWidth - width) + 0.5)
              root._clampScroll()
            onHeightChanged: root._clampScroll()
            onWidthChanged: root._clampScroll()
            visible: root._viewVisible("list", "main") && root.mainGroupKey === "none"
            opacity: root._viewOpacity("list", "main")
            anchors.fill: parent
            anchors.leftMargin: root.leftMargin
            anchors.rightMargin: root.rightMargin
            anchors.topMargin: Ui.s
            anchors.bottomMargin: Ui.s
            clip: true
            model: root.mainGroupKey === "none" ? root.viewModel : []
            flow: GridView.FlowTopToBottom
            cellWidth: root.listColumnWidth
            cellHeight: root.rowHeight
            reuseItems: true
            boundsBehavior: Flickable.StopAtBounds
            interactive: false
            add: GroupAddTransition {}
            remove: GroupRemoveTransition {}
            displaced: GroupDisplacedTransition {}
            delegate: CompactSlot {}
          }

          GridView {
            id: gridView
            objectName: "fileManagerGrid"

            Component.onCompleted: root.gridViewRef = gridView
            onContentHeightChanged: root._clampScroll()
            onContentWidthChanged: root._clampScroll()
            onContentYChanged: if (contentY < originY
              || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
              root._clampScroll()
            onContentXChanged: if (contentX < 0
              || contentX > Math.max(0, contentWidth - width) + 0.5)
              root._clampScroll()
            onHeightChanged: root._clampScroll()
            onCellWidthChanged: root._scheduleGridReanchor(false)
            onCellHeightChanged: root._scheduleGridReanchor(false)
            onVisibleChanged: if (visible) root._scheduleGridReanchor(false)
            visible: root._viewVisible("icons", "main") && root.mainGroupKey === "none"
            opacity: root._viewOpacity("icons", "main")
            anchors.fill: parent
            anchors.leftMargin: root.leftMargin
            anchors.rightMargin: root.rightMargin
            anchors.topMargin: Ui.s
            anchors.bottomMargin: Ui.s
            clip: true
            model: root.mainGroupKey === "none" ? root.viewModel : []
            cellWidth: root.cellWidth
            cellHeight: root.cellHeight
            reuseItems: true
            boundsBehavior: Flickable.StopAtBounds
            interactive: false
            add: GroupAddTransition {}
            remove: GroupRemoveTransition {}
            displaced: GroupDisplacedTransition {}
            delegate: GridSlot {}
          }

          GroupedChunkView {
            id: groupedCompactList
            objectName: "fileManagerGroupedCompactList"
            Component.onCompleted: root.groupedCompactListViewRef = groupedCompactList
            anchors.fill: parent
            anchors.leftMargin: root.leftMargin
            anchors.rightMargin: root.rightMargin
            anchors.topMargin: Ui.s
            anchors.bottomMargin: Ui.s
            visible: root._viewVisible("list", "main") && root.mainGroupKey !== "none"
            opacity: root._viewOpacity("list", "main")
            listMode: true
            chunkData: root._mainChunks
            splitPane: false
            onContentHeightChanged: root._clampScroll()
            onContentWidthChanged: root._clampScroll()
            onContentYChanged: if (contentY < originY
              || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
              root._clampScroll()
            onHeightChanged: root._clampScroll()
            onWidthChanged: {
              root._clampScroll()
              root._scheduleGroupedRelayout(false)
            }
          }

          GroupedChunkView {
            id: groupedGrid
            objectName: "fileManagerGroupedGrid"
            Component.onCompleted: root.groupedGridViewRef = groupedGrid
            anchors.fill: parent
            anchors.leftMargin: root.leftMargin
            anchors.rightMargin: root.rightMargin
            anchors.topMargin: Ui.s
            anchors.bottomMargin: Ui.s
            visible: root._viewVisible("icons", "main") && root.mainGroupKey !== "none"
            opacity: root._viewOpacity("icons", "main")
            listMode: false
            chunkData: root._mainChunks
            splitPane: false
            onContentHeightChanged: root._clampScroll()
            onContentWidthChanged: root._clampScroll()
            onContentYChanged: if (contentY < originY
              || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
              root._clampScroll()
            onHeightChanged: root._clampScroll()
            onWidthChanged: {
              root._clampScroll()
              root._scheduleGroupedRelayout(false)
            }
          }

          // Declared after the views but below the z:2 rubber-band in
          // the wheel chain: Ctrl-wheel is zoom (handled and accepted
          // by the rubber-band first), plain wheel falls through it
          // unaccepted to this shared detent handler, and accepted
          // here it never reaches the views' own wheel handling.
          WheelBoost {
            id: mainWheelBoost

            scrollTarget: root._viewForMode(root.mainViewMode, false)
            step: root.mainViewMode === "icons"
              ? Math.max(48, root.cellHeight * 0.6)
              : root.mainViewMode === "list"
                ? (root._paneGroupedGrid(false)
                  ? Math.max(48, root.rowHeight * 3)
                  : Math.max(48, root.listColumnWidth * 0.5))
                : Math.max(48, root.rowHeight * 3)
            verticalToHorizontal: root.mainViewMode === "list"
              && !root._paneGroupedGrid(false)
            ignoreModifiers: Qt.ControlModifier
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
            visible: listView.visible
            ScrollBar {
              objectName: "fileManagerVerticalScroll"
              anchors.fill: parent
              flickable: listView
              thickness: 3
              restingOpacity: 0.38
            }
          }
          Item {
            readonly property var scrollView: root._viewVisible("list", "main")
              && root._paneGroupedGrid(false)
              ? root._viewForMode("list", false) : root._viewForMode("icons", false)
            anchors.right: parent.right
            anchors.rightMargin: 1
            anchors.top: root._viewVisible("list", "main") ? parent.top : listView.top
            anchors.topMargin: 4
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 4
            width: 3
            z: 4
            visible: scrollView ? scrollView.visible : false
            ScrollBar {
              objectName: "fileManagerVerticalScroll"
              anchors.fill: parent
              flickable: parent ? parent.scrollView : null
              thickness: 3
              restingOpacity: 0.38
            }
          }

          // Detailed rows are wider than the viewport when enough columns are
          // enabled. The shared ScrollBar is vertical-only, so this is the
          // horizontal twin: same hairline thumb, same drag-to-scroll model.
          Item {
            id: detailHScroll
            objectName: "fileManagerHorizontalScroll"
            // Details rows and conventional-list columns both overflow
            // horizontally, so one hairline bar serves whichever is visible.
            readonly property var targetView: root.listActive
              ? (root._paneGroupedGrid(false) ? root._viewForMode("list", false) : compactList)
              : listView
            visible: root.mainViewMode !== "icons"
              && targetView.contentWidth > targetView.width + 0.5
            anchors.left: targetView.left
            anchors.right: targetView.right
            anchors.bottom: targetView.bottom
            anchors.bottomMargin: 2
            height: 6
            z: 6
            readonly property bool active: scrollDrag.containsMouse
              || scrollDrag.pressed || targetView.moving
            opacity: active ? 1 : 0
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.InOutQuad }
            }

            readonly property real maxScroll: Math.max(1,
              targetView.contentWidth - targetView.width)
            readonly property real thumbWidth: Math.max(24,
              width * targetView.width / Math.max(targetView.width, targetView.contentWidth))

            Rectangle {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              height: 4
              radius: 2
              color: Ui.tint("foreground_1", 0.08)
            }
            Rectangle {
              width: detailHScroll.thumbWidth
              height: 4
              anchors.verticalCenter: parent.verticalCenter
              radius: 2
              color: Ui.tint("foreground_1", scrollDrag.pressed ? 0.65 : 0.42)
              x: (parent.width - width)
                * (detailHScroll.targetView.contentX / detailHScroll.maxScroll)
            }
            MouseArea {
              id: scrollDrag
              anchors.fill: parent
              hoverEnabled: true
              property real pressX: 0
              property real pressContentX: 0
              onWheel: (wheel) => {
                const rawPixel = wheel.pixelDelta.x !== 0
                  ? wheel.pixelDelta.x : wheel.pixelDelta.y
                const rawAngle = wheel.angleDelta.x !== 0
                  ? wheel.angleDelta.x : wheel.angleDelta.y
                const delta = rawPixel !== 0 ? rawPixel : (rawAngle / 120) * 64
                if (delta === 0) return
                mainWheelBoost.scrollXBy(delta)
                wheel.accepted = true
              }
              onPressed: (mouse) => {
                scrollDrag.pressX = mouse.x
                scrollDrag.pressContentX = detailHScroll.targetView.contentX
              }
              onPositionChanged: (mouse) => {
                if (!pressed) return
                const travel = detailHScroll.width - detailHScroll.thumbWidth
                if (travel <= 0) return
                const delta = (mouse.x - scrollDrag.pressX)
                  * detailHScroll.maxScroll / travel
                detailHScroll.targetView.contentX = Math.max(0,
                  Math.min(detailHScroll.maxScroll, scrollDrag.pressContentX + delta))
              }
            }
          }

          EmptyState {
            anchors.centerIn: parent
            width: 320
            // Loading is status-bar work now: the file view stays blank while
            // the first rows arrive instead of flashing a placeholder.
            visible: root.rows.length === 0 && !root.loading && !root.searching
            iconName: root.loadError !== "" ? "circle-alert"
              : root.trashOpen ? "trash"
              : root.searchOpen
                ? (root.queryMode === "filter" ? "filter" : "search")
                : "file-folder"
            text: root.loadError !== "" ? root.loadError
              : root.searchOpen
                ? (root.queryMode === "filter"
                  ? "No entries match this filter" : "No matches in this folder")
              : root.trashOpen ? "The Trash is empty"
              : "This folder is empty"
            textSize: Ui.fontS
            iconSize: 42
          }

          ListingContinuation { split: false }
        }

        // ---------------------------------------------------------- split view
        // Two real panes share the file view. Opening the split grows the
        // right pane while the left one shrinks by the same amount; closing
        // reverses it. Nothing overlays the left listing.
        Rectangle {
          id: splitResizer
          objectName: "fileManagerSplitResizer"
          visible: root.splitReveal > 0.9
          x: splitPane.x
          width: 8
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: 3
          color: "transparent"
          Rectangle {
            objectName: "fileManagerSplitSeparator"
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 1
            color: splitResizeHover.containsMouse || splitResizeHover.pressed
              ? Ui.tint("accent", 0.45) : Ui.tint("foreground_1", 0.13)
            Behavior on color {
              enabled: MotionPolicy.enabled
              ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
          MouseArea {
            id: splitResizeHover
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.LeftButton
            preventStealing: true
            cursorShape: Qt.SplitHCursor
            onPressed: (mouse) =>
              root._splitResizePress(mapToItem(content, mouse.x, 0).x)
            onPositionChanged: (mouse) => {
              if (pressed) root._splitResizeMove(mapToItem(content, mouse.x, 0).x)
            }
            onReleased: root._splitResizeEnd()
            onCanceled: root._splitResizeEnd()
          }
        }

        Rectangle {
          id: splitPane
          objectName: "fileManagerSplit"
          visible: root.splitVisibleWidth > 0.001
          width: root.splitVisibleWidth
          height: parent.height
          y: 0
          x: listingArea.x + listingArea.width
          clip: true
          color: Ui.solid("background_0")
          border.width: 0
          border.color: "transparent"

          Rectangle {
            objectName: "fileManagerSplitDropHighlight"
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.top: parent.top
            anchors.topMargin: splitTabStrip.height + splitRootStrip.height + 1
            anchors.margins: 1
            z: 3
            visible: root._dragActive && root._dragDropPane === "split"
            // Hovering a destination folder fades the pane wash out instead
            // of painting two highlights for one move; leaving the folder
            // restores it while the pointer stays in the pane. Both states
            // come from the same drop-target value the transfer reads.
            opacity: root._dragDropFolder !== "" ? 0 : 1
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
            color: Ui.tint("accent", 0.06)
            border.width: 1
            border.color: Ui.tint("accent", 0.55)
            radius: 0
          }

          Column {
            // The pane reveals by clipping, so its content lays out at the
            // settled width on every frame. Sizing this column from the
            // animated pane width reflowed every row and the tab strip while
            // the pane opened or closed.
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: root.splitActiveWidth
            spacing: 0

            PaneTabBar {
              id: splitTabStrip
              objectName: "fileManagerSplitTabs"
              namePrefix: "fileManagerSplitTab"
              pane: "split"
              focused: root.splitFocused
              dropTabId: root._dragTabPane === "split" ? root._dragTabId : ""
              // A settled height: the pane clips the strip horizontally as it
              // grows, so the file view below never reflows vertically during
              // the entrance or exit.
              width: parent.width
              height: 36
              z: 3
              tabRows: root.splitTabs
              currentId: root.activeSplitTabId
              onActivated: root._activateSplitTab(id)
              onClosed: root._closeSplitTab(id)
              onAdded: root._newSplitTab(root.splitDir !== "" ? root.splitDir : root.dir, true)
            }

            // The split tab carries its own elevation. Its warning must sit
            // inside this pane, or a root tab on the left would look like it
            // also applies to the normal folder on the right.
            RootWarningBanner {
              id: splitRootStrip

              bannerName: "fileManagerSplitRootBanner"
              iconName: "fileManagerSplitRootIcon"
              labelName: "fileManagerSplitRootLabel"
              exitName: "fileManagerSplitRootExit"
              width: parent.width
              height: root.splitRootBrowseActive ? 28 : 0
              onExitRequested: root._exitRootBrowse("split")
            }

            // Split view is the same file view, not a second window: no path
            // chrome or toolbar of its own. The main toolbar targets the
            // focused pane.
            Item {
              width: parent.width
              height: Math.max(0, parent.height - splitTabStrip.height
                - splitRootStrip.height)
              clip: true

              // The split header lands with its pane, exactly like the main
              // one: no separate reveal, no band that has to catch up.
              Item {
                id: splitDetailsHeader
                objectName: "fileManagerSplitDetailsHeader"

                visible: root.splitDetailsActive
                x: root.leftMargin - splitList.contentX
                anchors.top: parent.top
                width: root.splitTableWidth - 2 * Ui.s
                height: root.splitDetailsActive ? root.splitRowHeight : 0
                clip: true
                z: 4
                Row {
                  y: 0
                  width: parent.width
                  height: root.splitRowHeight
                  spacing: Ui.s
                  Item {
                    width: root.splitRowIconSize + root.splitTreeChevronSlotWidth
                    height: root.splitRowIconSize
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  ColumnHeader {
                    objectName: "fileManagerSplitNameHeader"
                    label: "Name"
                    key: "name"
                    pane: "split"
                    colWidth: root.splitNameColumnWidth
                    resizable: true
                  }
                  Repeater {
                    model: root.visibleDetailColumns
                    delegate: ColumnHeader {
                      required property var modelData
                      label: modelData.label
                      key: modelData.key
                      pane: "split"
                      colWidth: root._detailColumnWidth(modelData.key)
                      alignRight: modelData.alignRight
                      sortable: modelData.sortable !== false
                      resizable: true
                      reorderable: true
                    }
                  }
                }
              }

              // The split pane's details view gets the same tail fill so the
              // two panes end their striping on the same rule.
              Item {
                id: splitZebraTail
                objectName: "fileManagerSplitZebraTail"
                readonly property real tailY: splitList.originY
                  + splitList.contentHeight - splitList.contentY
                readonly property int baseRow: {
                  if (root.splitTreeActive || root._splitTreeModeClosing) {
                    const rows = root._splitViewModelRows
                    if (rows.length === 0) return 0
                    const last = Number(rows[rows.length - 1]?.stripe ?? 0)
                    return last === 1 ? 0 : 1
                  }
                  return Math.round(splitList.contentHeight / root.splitRowHeight)
                }
                visible: root.splitDetailsActive
                  && (root.splitGroupKey === "none" || root.splitTreeActive)
                  && tailY > -0.5 && tailY < splitList.height - 0.5
                x: splitList.x
                y: splitList.y + Math.max(0, tailY)
                width: splitList.width
                height: Math.max(0, splitList.height - Math.max(0, tailY))
                clip: true
                Repeater {
                  model: Math.max(0, Math.ceil(splitList.height / root.splitRowHeight) + 2)
                  Rectangle {
                    required property int index
                    width: splitZebraTail.width
                    height: root.splitRowHeight
                    y: index * root.splitRowHeight
                    color: (splitZebraTail.baseRow + index) % 2 === 1
                      ? Ui.tint("foreground_1", 0.035) : "transparent"
                  }
                }
              }

              ListView {
                id: splitList
                objectName: "fileManagerSplitList"
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.top: splitDetailsHeader.visible ? splitDetailsHeader.bottom : parent.top
                anchors.bottom: parent.bottom
                anchors.leftMargin: root.leftMargin
                anchors.rightMargin: root.rightMargin
                anchors.topMargin: splitDetailsHeader.visible ? 0 : Ui.s
                anchors.bottomMargin: Ui.s
                clip: true
                onContentHeightChanged: {
                  root._clampSplitScroll()
                  root._treeEnsureLoadedSoon(true)
                }
                onContentWidthChanged: root._clampSplitScroll()
                onContentYChanged: {
                  if (contentY < originY
                      || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
                    root._clampSplitScroll()
                  root._treeEnsureLoadedSoon(true)
                }
                onContentXChanged: if (contentX < 0
                  || contentX > Math.max(0, contentWidth - width) + 0.5)
                  root._clampSplitScroll()
                onHeightChanged: {
                  root._clampSplitScroll()
                  root._treeEnsureLoadedSoon(true)
                }
                onWidthChanged: root._clampSplitScroll()
                onVisibleChanged: if (visible) root._scheduleDetailsRelayout(true)
                model: root.splitViewModel
                visible: root._viewVisible("details", "split")
                opacity: root._viewOpacity("details", "split")
                reuseItems: true
                boundsBehavior: Flickable.StopAtBounds
                interactive: false
                contentWidth: Math.max(width, root.splitTableWidth)
                section.property: "section"
                section.criteria: ViewSection.FullString
                section.delegate: Component {
                  DetailsGroupHeader {
                    splitPane: true
                    owningView: splitList
                  }
                }
                add: GroupAddTransition {}
                remove: GroupRemoveTransition {}
                displaced: GroupDisplacedTransition {}
                delegate: DetailsSlot { secondary: true }
              }

              GridView {
                id: splitCompactList
                objectName: "fileManagerSplitCompactList"

                Component.onCompleted: root.splitCompactListViewRef = splitCompactList
                onContentHeightChanged: root._clampSplitScroll()
                onContentWidthChanged: root._clampSplitScroll()
                onContentYChanged: if (contentY < originY
                  || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
                  root._clampSplitScroll()
                onContentXChanged: if (contentX < 0
                  || contentX > Math.max(0, contentWidth - width) + 0.5)
                  root._clampSplitScroll()
                onHeightChanged: root._clampSplitScroll()
                onWidthChanged: root._clampSplitScroll()
                visible: root._viewVisible("list", "split") && root.splitGroupKey === "none"
                opacity: root._viewOpacity("list", "split")
                anchors.fill: parent
                anchors.leftMargin: root.leftMargin
                anchors.rightMargin: root.rightMargin
                anchors.topMargin: Ui.s
                anchors.bottomMargin: Ui.s
                clip: true
                model: root.splitGroupKey === "none" ? root.splitViewModel : []
                flow: GridView.FlowTopToBottom
                cellWidth: root.splitListColumnWidth
                cellHeight: root.splitRowHeight
                reuseItems: true
                boundsBehavior: Flickable.StopAtBounds
                interactive: false
                add: GroupAddTransition {}
                remove: GroupRemoveTransition {}
                displaced: GroupDisplacedTransition {}
                delegate: CompactSlot { secondary: true }
              }

              GridView {
                id: splitGrid
                objectName: "fileManagerSplitGrid"
                anchors.fill: parent
                anchors.leftMargin: root.leftMargin
                anchors.rightMargin: root.rightMargin
                anchors.topMargin: Ui.s
                anchors.bottomMargin: Ui.s
                visible: root._viewVisible("icons", "split") && root.splitGroupKey === "none"
                opacity: root._viewOpacity("icons", "split")
                clip: true
                onContentHeightChanged: root._clampSplitScroll()
                onContentWidthChanged: root._clampSplitScroll()
                onContentYChanged: if (contentY < originY
                  || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
                  root._clampSplitScroll()
                onContentXChanged: if (contentX < 0
                  || contentX > Math.max(0, contentWidth - width) + 0.5)
                  root._clampSplitScroll()
                onHeightChanged: root._clampSplitScroll()
                onCellWidthChanged: root._scheduleGridReanchor(true)
                onCellHeightChanged: root._scheduleGridReanchor(true)
                onVisibleChanged: if (visible) root._scheduleGridReanchor(true)
                cellWidth: root.splitCellWidth
                cellHeight: root.splitCellHeight
                reuseItems: true
                boundsBehavior: Flickable.StopAtBounds
                interactive: false
                model: root.splitGroupKey === "none" ? root.splitViewModel : []
                add: GroupAddTransition {}
                remove: GroupRemoveTransition {}
                displaced: GroupDisplacedTransition {}
                delegate: GridSlot { secondary: true }
              }

              GroupedChunkView {
                id: splitGroupedCompactList
                objectName: "fileManagerGroupedSplitCompactList"
                Component.onCompleted: root.splitGroupedCompactListViewRef = splitGroupedCompactList
                anchors.fill: parent
                anchors.leftMargin: root.leftMargin
                anchors.rightMargin: root.rightMargin
                anchors.topMargin: Ui.s
                anchors.bottomMargin: Ui.s
                visible: root._viewVisible("list", "split") && root.splitGroupKey !== "none"
                opacity: root._viewOpacity("list", "split")
                listMode: true
                chunkData: root._splitChunks
                splitPane: true
                onContentHeightChanged: root._clampSplitScroll()
                onContentWidthChanged: root._clampSplitScroll()
                onContentYChanged: if (contentY < originY
                  || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
                  root._clampSplitScroll()
                onHeightChanged: root._clampSplitScroll()
                onWidthChanged: {
                  root._clampSplitScroll()
                  root._scheduleGroupedRelayout(true)
                }
              }

              GroupedChunkView {
                id: splitGroupedGrid
                objectName: "fileManagerGroupedSplitGrid"
                Component.onCompleted: root.splitGroupedGridViewRef = splitGroupedGrid
                anchors.fill: parent
                anchors.leftMargin: root.leftMargin
                anchors.rightMargin: root.rightMargin
                anchors.topMargin: Ui.s
                anchors.bottomMargin: Ui.s
                visible: root._viewVisible("icons", "split") && root.splitGroupKey !== "none"
                opacity: root._viewOpacity("icons", "split")
                listMode: false
                chunkData: root._splitChunks
                splitPane: true
                onContentHeightChanged: root._clampSplitScroll()
                onContentWidthChanged: root._clampSplitScroll()
                onContentYChanged: if (contentY < originY
                  || contentY > originY + Math.max(0, contentHeight - height) + 0.5)
                  root._clampSplitScroll()
                onHeightChanged: root._clampSplitScroll()
                onWidthChanged: {
                  root._clampSplitScroll()
                  root._scheduleGroupedRelayout(true)
                }
              }

              WheelBoost {
                id: splitWheelBoost

                scrollTarget: root._viewForMode(root.splitViewMode, true)
                step: root.splitViewMode === "icons"
                  ? Math.max(48, root.splitCellHeight * 0.6)
                  : root.splitViewMode === "list"
                    ? (root._paneGroupedGrid(true)
                      ? Math.max(48, root.splitRowHeight * 3)
                      : Math.max(48, root.splitListColumnWidth * 0.5))
                    : Math.max(48, root.splitRowHeight * 3)
                verticalToHorizontal: root.splitViewMode === "list"
                  && !root._paneGroupedGrid(true)
                ignoreModifiers: Qt.ControlModifier
              }

              MouseArea {
                id: splitRubberBand
                objectName: "fileManagerSplitRubberBand"

                anchors.fill: parent
                z: 2
                enabled: root.renamingPath === ""
                acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
                preventStealing: true
                property int selectionPressIndex: -1
                property bool selectionPressOnSelected: false
                property int selectionPressModifiers: 0
                onPressed: (mouse) => {
                  root._dismissClickPending = false
                  const header = root._groupHeaderAt(mouse.x, mouse.y, true,
                    splitRubberBand)
                  if (header !== null) {
                    root._focusPane("split")
                    if (root._queryFieldFocused()) root._focusView()
                    return
                  }
                  if (mouse.button !== Qt.LeftButton) return
                  root._focusPane("split")
                  if (root._queryFieldFocused()) root._focusView()
                  root._dragReset()
                  const chevronHit = root._treeChevronHit(mouse.x, mouse.y, true)
                  if (chevronHit !== null && chevronHit.chevron
                      && chevronHit.row?.isDir === true) {
                    const chevronPath = String(chevronHit.row.path ?? "")
                    const now = Date.now()
                    if (root._splitChevronPath === chevronPath
                        && now - root._splitChevronAt < 260) {
                      root._splitChevronPath = ""
                      root._splitChevronAt = 0
                      return
                    }
                    root._splitChevronPath = chevronPath
                    root._splitChevronAt = now
                    root._toggleTreeRow(chevronHit.row, true)
                    return
                  }
                  const index = root._splitRowIndexAt(mouse.x, mouse.y)
                  if (index === null || index === -2) return
                  if (index >= 0) {
                    const row = root._hitRow(index, true)
                    if (!row) return
                    const already = root._splitSelectedLookup[root._rowIdentity(row)] === true
                    const additive = (mouse.modifiers
                      & (Qt.ControlModifier | Qt.ShiftModifier)) !== 0
                    splitRubberBand.selectionPressIndex = index
                    splitRubberBand.selectionPressOnSelected = already
                    splitRubberBand.selectionPressModifiers = mouse.modifiers
                    if (!already || additive)
                      root._selectHitIndex(index, true, mouse.modifiers, false)
                    if (root._dragCanStart("split")) {
                      root._dragCandidatePaths = root._dragPathsForPane("split", index)
                      root._dragSourcePane = "split"
                      root._dragPressX = mouse.x
                      root._dragPressY = mouse.y
                    }
                    return
                  }
                  if (root.splitDetailsActive && mouse.y < splitDetailsHeader.height) return
                  root._splitRubberBegin(mouse.x, mouse.y)
                }
                onClicked: (mouse) => {
                  root._focusPane("split")
                  const header = root._groupHeaderAt(mouse.x, mouse.y, true,
                    splitRubberBand)
                  if (header !== null) {
                    if (mouse.button === Qt.LeftButton) {
                      root._focusView()
                      root._toggleGroupCollapsed(true, String(header.groupId ?? ""))
                    } else if (mouse.button === Qt.RightButton) {
                      root._focusView()
                      root._openSplitEmptyMenu(mapToItem(content, mouse.x, mouse.y))
                    }
                    return
                  }
                  const index = root._splitRowIndexAt(mouse.x, mouse.y)
                  if (index === null) return
                  const hitRow = index >= 0 ? root._hitRow(index, true) : null
                  if (mouse.button === Qt.MiddleButton) {
                    if (hitRow !== null && hitRow.isDir === true) {
                      root._openInNewTab(hitRow.path, false)
                    }
                    return
                  }
                  if (mouse.button !== Qt.RightButton) return
                  root._focusView()
                  if (index >= 0 && hitRow !== null) {
                    root._openSplitRowMenu(hitRow,
                      mapToItem(content, mouse.x, mouse.y))
                    return
                  }
                  if (index === -2) {
                    root._openSplitEmptyMenu(mapToItem(content, mouse.x, mouse.y))
                    return
                  }
                  if (root.splitDetailsActive && mouse.y < splitDetailsHeader.height) return
                  root._openSplitEmptyMenu(mapToItem(content, mouse.x, mouse.y))
                }
                onPositionChanged: (mouse) => {
                  if (root._updateFileDrag(splitRubberBand, mouse)) return
                  root._splitRubberMove(mouse.x, mouse.y)
                }
                onReleased: (mouse) => {
                  if (root._dragActive) {
                    if (root._bookmarkDragHot && root._dragPath !== "")
                      root._addBookmark(root._dragPath, root._bookmarkDropIndex)
                    else
                      root._dropOnOtherPane(mouse.modifiers)
                    root._dragReset()
                    root._splitRubberEnd()
                    return
                  }
                  if (mouse.button === Qt.LeftButton
                      && root._groupHeaderAt(mouse.x, mouse.y, true, splitRubberBand)
                        === null
                      && splitRubberBand.selectionPressOnSelected
                      && (splitRubberBand.selectionPressModifiers
                        & (Qt.ControlModifier | Qt.ShiftModifier)) === 0
                      && root.splitSelectedPaths.length > 1
                      && root._splitRowIndexAt(mouse.x, mouse.y)
                        === splitRubberBand.selectionPressIndex) {
                    root._collapseSplitSelectionTo(splitRubberBand.selectionPressIndex)
                  }
                  root._dragReset()
                  root._splitRubberEnd()
                }
                onCanceled: {
                  root._dragReset()
                  root._splitRubberEnd()
                }
                onWheel: (wheel) => {
                  if ((wheel.modifiers & Qt.ControlModifier) !== 0) {
                    root._zoomWheel(wheel, "split")
                    wheel.accepted = true
                  } else {
                    wheel.accepted = false
                  }
                }
                onDoubleClicked: (mouse) => {
                  if (mouse.button !== Qt.LeftButton) return
                  if (root._dismissClickPending) {
                    root._dismissClickPending = false
                    return
                  }
                  if (root._groupHeaderAt(mouse.x, mouse.y, true, splitRubberBand)
                      !== null) return
                  const index = root._splitRowIndexAt(mouse.x, mouse.y)
                  if (index === null || index === -2) return
                  if (index < 0) {
                    if (!root.splitDetailsActive || mouse.y >= splitDetailsHeader.height)
                      root._runEmptyDoubleClick("split")
                    return
                  }
                  const row = root._hitRow(index, true)
                  if (!row) return
                  const chevronHit = root._treeChevronHit(mouse.x, mouse.y, true)
                  if (chevronHit !== null && chevronHit.chevron) return
                  if (root.splitTreeActive && row.isDir === true) {
                    root._toggleTreeRow(row, true)
                    return
                  }
                  root._activateSplitRow(row)
                }
              }

              Rectangle {
                visible: root._splitRubberActive
                z: 5
                x: Math.min(root._splitRubberStartX, root._splitRubberX)
                y: Math.min(root._splitRubberStartY, root._splitRubberY)
                width: Math.abs(root._splitRubberX - root._splitRubberStartX)
                height: Math.abs(root._splitRubberY - root._splitRubberStartY)
                color: Ui.tint("accent", 0.1)
                border.width: 1
                border.color: Ui.tint("accent", 0.55)
              }

              Item {
                anchors.right: parent.right
                anchors.rightMargin: 1
                anchors.top: splitList.top
                anchors.topMargin: 4
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 4
                width: 3
                z: 4
                visible: splitList.visible
                ScrollBar {
                  objectName: "fileManagerSplitVerticalScroll"
                  anchors.fill: parent
                  flickable: splitList
                  thickness: 3
                  restingOpacity: 0.38
                }
              }
              Item {
                readonly property var scrollView: root._viewVisible("list", "split")
                  && root._paneGroupedGrid(true)
                  ? root._viewForMode("list", true) : root._viewForMode("icons", true)
                anchors.right: parent.right
                anchors.rightMargin: 1
                anchors.top: root._viewVisible("list", "split") ? parent.top : splitList.top
                anchors.topMargin: 4
                anchors.bottom: parent.bottom
                anchors.bottomMargin: 4
                width: 3
                z: 4
                visible: scrollView ? scrollView.visible : false
                ScrollBar {
                  objectName: "fileManagerSplitVerticalScroll"
                  anchors.fill: parent
                  flickable: parent ? parent.scrollView : null
                  thickness: 3
                  restingOpacity: 0.38
                }
              }

              Item {
                id: splitHScroll
                objectName: "fileManagerSplitHorizontalScroll"
                readonly property var targetView: root.splitListActive
                  ? (root._paneGroupedGrid(true)
                    ? root._viewForMode("list", true) : splitCompactList)
                  : splitList
                visible: root.splitViewMode !== "icons"
                  && targetView.contentWidth > targetView.width + 0.5
                anchors.left: targetView.left
                anchors.right: targetView.right
                anchors.bottom: targetView.bottom
                anchors.bottomMargin: 2
                height: 6
                z: 6
                readonly property bool active: splitScrollDrag.containsMouse
                  || splitScrollDrag.pressed || targetView.moving
                opacity: active ? 1 : 0
                Behavior on opacity {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.InOutQuad }
                }
                readonly property real maxScroll: Math.max(1,
                  targetView.contentWidth - targetView.width)
                readonly property real thumbWidth: Math.max(24,
                  width * targetView.width
                    / Math.max(targetView.width, targetView.contentWidth))

                Rectangle {
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  height: 4
                  radius: 2
                  color: Ui.tint("foreground_1", 0.08)
                }
                Rectangle {
                  width: splitHScroll.thumbWidth
                  height: 4
                  anchors.verticalCenter: parent.verticalCenter
                  radius: 2
                  color: Ui.tint("foreground_1", splitScrollDrag.pressed ? 0.65 : 0.42)
                  x: (parent.width - width)
                    * (splitHScroll.targetView.contentX / splitHScroll.maxScroll)
                }
                MouseArea {
                  id: splitScrollDrag
                  anchors.fill: parent
                  hoverEnabled: true
                  property real pressX: 0
                  property real pressContentX: 0
                  onWheel: (wheel) => {
                    const rawPixel = wheel.pixelDelta.x !== 0
                      ? wheel.pixelDelta.x : wheel.pixelDelta.y
                    const rawAngle = wheel.angleDelta.x !== 0
                      ? wheel.angleDelta.x : wheel.angleDelta.y
                    const delta = rawPixel !== 0 ? rawPixel : (rawAngle / 120) * 64
                    if (delta === 0) return
                    splitHScroll.targetView.contentX = Math.max(0,
                      Math.min(splitHScroll.maxScroll,
                        splitHScroll.targetView.contentX + delta))
                    wheel.accepted = true
                  }
                  onPressed: (mouse) => {
                    splitScrollDrag.pressX = mouse.x
                    splitScrollDrag.pressContentX = splitHScroll.targetView.contentX
                  }
                  onPositionChanged: (mouse) => {
                    if (!pressed) return
                    const travel = splitHScroll.width - splitHScroll.thumbWidth
                    if (travel <= 0) return
                    const delta = (mouse.x - splitScrollDrag.pressX)
                      * splitHScroll.maxScroll / travel
                    splitHScroll.targetView.contentX = Math.max(0,
                      Math.min(splitHScroll.maxScroll,
                        splitScrollDrag.pressContentX + delta))
                  }
                }
              }

              ListingContinuation { split: true }

              EmptyState {
                anchors.centerIn: parent
                width: Math.min(320, parent.width - 24)
                visible: root.splitRows.length === 0 && !root.splitLoading
                  && !root.splitSearching
                iconName: root.splitError !== "" ? "circle-alert"
                  : root.splitSearchOpen
                    ? (root.splitQueryMode === "filter" ? "filter" : "search")
                    : "file-folder"
                text: root.splitError !== "" ? root.splitError
                  : root.splitSearchOpen
                    ? (root.splitQueryMode === "filter"
                      ? "No entries match this filter" : "No matches in this folder")
                    : "This folder is empty"
                textSize: Ui.fontS
                iconSize: 42
              }
            }
          }
        }

        Divider {
          id: previewBorder
          objectName: "fileManagerPreviewBorder"
          anchors.left: previewPane.left
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          width: 1
          z: 2
          color: previewResizeHover.containsMouse || previewResizeHover.pressed
            ? Ui.tint("accent", 0.45) : Ui.tint("foreground_1", 0.13)
          Behavior on color {
            enabled: MotionPolicy.enabled
            ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
          visible: root.previewDocked && previewPane.visible
        }

        Rectangle {
          id: previewResizer
          objectName: "fileManagerPreviewResizer"

          // The handle sits inside the preview edge. Straddling the border
          // would cover the split pane's scrollbar on the other side.
          x: previewPane.x
          width: 10
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          z: 20
          visible: root.previewDocked && previewPane.visible
          color: "transparent"
          MouseArea {
            id: previewResizeHover
            anchors.fill: parent
            enabled: root.prefs.preview && !root.modalActive
            hoverEnabled: root.prefs.preview && !root.modalActive
            acceptedButtons: Qt.LeftButton
            preventStealing: true
            cursorShape: Qt.SplitHCursor
            onPressed: (mouse) => {
              root._previewResizePressed = true
              root._previewResizeSceneX = mapToItem(content, mouse.x, 0).x
              root._previewResizeStartWidth = root.previewWidth
            }
            onPositionChanged: (mouse) => {
              if (!pressed) return
              root._resizePreview(mapToItem(content, mouse.x, 0).x)
            }
            onReleased: {
              root._previewResizePressed = false
              root._commitPreviewWidth()
            }
            onCanceled: {
              root._previewResizePressed = false
              root._commitPreviewWidth()
            }
          }
        }

        Rectangle {
          id: previewPane
          objectName: "fileManagerPreview"

          anchors.top: parent.top
          anchors.bottom: parent.bottom
          // The preview keeps its configured width, docked or revealed. Its
          // horizontal position follows the shared compact hover reveal: the
          // docked layout reserves previewLayoutWidth, and the compact overlay
          // slides the full panel in from the right without moving the listing.
          width: root.previewWidth
          x: previewPanelReveal.panelX
          z: root.compactLayout || root.compactReveal > 0.001 ? 40 : 0
          visible: root.previewLayoutWidth > 0.5
            || previewPanelReveal.reveal > 0.001
          clip: true
          color: Ui.solid("background_1")
          opacity: root.compactLayout
            ? Math.max(previewPanelReveal.reveal,
              root.previewLayoutWidth / Math.max(1, root.previewWidth)) : 1
          TapHandler { onTapped: root._focusView() }
          HoverHandler {
            id: previewPanelHover
            onHoveredChanged: previewPanelReveal.panelHovered = hovered
          }
          WheelHandler {
            enabled: root.compactLayout && previewPanelReveal.overlayOpen
            onWheel: (wheel) => wheel.accepted = true
          }

          Column {
            anchors.fill: parent
            anchors.margins: Ui.m
            spacing: Ui.m

            Rectangle {
              id: previewFrame
              width: parent.width
              // Keep the last painted aspect while the next image or video
              // thumbnail loads. Falling back to the fixed default height in
              // between made the preview box jump on every switch.
              property real _lastAspect: 0
              height: {
                const ratio = previewImage.hasThumbnail && previewImage.implicitWidth > 0
                  && previewImage.implicitHeight > 0
                  ? previewImage.implicitHeight / previewImage.implicitWidth
                  : previewFrame._lastAspect
                return ratio > 0
                  ? Math.max(90, Math.min(260, previewFrame.width * ratio)) : 138
              }
              function _rememberAspect() {
                if (!previewImage.hasThumbnail || previewImage.implicitWidth <= 0
                    || previewImage.implicitHeight <= 0) return
                previewFrame._lastAspect = previewImage.implicitHeight
                  / previewImage.implicitWidth
              }
              radius: RoundingPolicy.radius
              color: Ui.solid("background_2")
              clip: true
              FileManagerThumbnail {
                id: previewImage
                objectName: "fileManagerPreviewThumbnail"
                anchors.fill: parent
                // Trash entries are not previewed: they are pending restores,
                // not files to browse or play.
                entry: root.trashOpen ? null : root.focusSelectedRow
                active: previewPane.visible
                paused: root.settingsOpen || root.thumbnailCacheBusy
                priority: 2
                zoom: root.splitFocused ? root.splitZoom : root.zoom
                edge: 512
                fillMode: Image.PreserveAspectFit
                // One frame at a time: drop the previous raster immediately
                // so selecting another image never leaves the old one showing.
                retainWhileLoading: false
                // The animated GIF replaces the still once it is ready;
                // keeping both painted doubles the first frame behind
                // the movie.
                visible: previewGif.status !== Image.Ready
                onHasThumbnailChanged: previewFrame._rememberAspect()
                onImplicitWidthChanged: previewFrame._rememberAspect()
                onImplicitHeightChanged: previewFrame._rememberAspect()
              }
              // GIFs animate in place, like videos but with no transport
              // chrome: the thumbnail's first frame shows until the
              // animation is ready, and a decode failure falls back to it.
              AnimatedImage {
                id: previewGif

                objectName: "fileManagerPreviewGif"
                // AnimatedImage paints the movie at its natural size,
                // centred in the item, whatever the item size or
                // fillMode: filling the frame would leave a small GIF
                // floating over the thumbnail. Size it naturally and
                // scale the item to fit the frame instead.
                anchors.centerIn: parent
                width: implicitWidth
                height: implicitHeight
                transformOrigin: Item.Center
                scale: implicitWidth > 0 && implicitHeight > 0
                  ? Math.min(parent.width / implicitWidth,
                      parent.height / implicitHeight)
                  : 1
                smooth: true
                // Width-only cap: a two-dimensional sourceSize forces
                // the movie to that exact box, squashing wide GIFs
                // into a square; one dimension keeps the aspect.
                sourceSize: Qt.size(768, 0)
                // Asynchronous and uncached, like the Media Player's
                // animated image: a full-size decode must not block the
                // GUI thread, and switching files must not retain a
                // full-resolution pixmap per GIF in the shared cache.
                asynchronous: true
                cache: false
                visible: status === Image.Ready
                playing: root._previewGifEligible && previewPane.visible
                  && !root.settingsOpen && !root.thumbnailCacheBusy
                  && (root.window?.visible ?? true)
                source: root._previewGifEligible
                  ? FileUri.toUri(String(root.focusSelectedRow.path))
                  : ""
              }
              Loader {
                id: previewVideoLoader
                objectName: "fileManagerPreviewVideo"
                anchors.fill: parent
                // The multimedia backend is created only for a local video
                // row in a visible preview pane. Leaving the row tears the
                // player down, so a stale decoder is never kept around.
                active: previewPane.visible && !root.settingsOpen
                  && !root.thumbnailCacheBusy && !root.trashOpen
                  && (root.window?.visible ?? true)
                  && root.focusSelectedRow !== null
                  && String(root.focusSelectedRow.kind ?? "") === "video"
                  && String(root.focusSelectedRow.path ?? "").startsWith("/")
                  && !root._isRemoteUri(root.focusSelectedRow.path)
                sourceComponent: FileManagerPreviewVideo {
                  entry: root.focusSelectedRow
                }
              }
              Icon {
                anchors.centerIn: parent
                visible: previewImage.showPlaceholder
                  && !(previewVideoLoader.item?.hasVideo ?? false)
                  && previewGif.status !== Image.Ready
                size: 48
                name: root.focusSelectedRow !== null
                  ? root._iconOf(root.focusSelectedRow) : "file"
                colorKey: root._iconColorKey(root.focusSelectedRow)
              }
            }

            ScrollLabel {
              objectName: "fileManagerPreviewName"
              visible: root.focusSelectedRow !== null
              width: parent.width
              height: implicitHeight
              text: root.focusSelectedRow !== null
                ? root.focusSelectedRow.name : ""
              color: Ui.solid("foreground_0")
              fontSize: Ui.fontM
              fontBold: true
              // No elision in the preview title: it either fits whole,
              // or the marquee travels to reveal the rest. Resizing the
              // pane re-measures live — widening past the natural width
              // parks the marquee, narrowing restarts it from the head.
              idleElide: Text.ElideNone
              opticalCenter: false
              startPauseMs: 900
              textFormat: Text.PlainText
            }

            Text {
              objectName: "fileManagerPreviewPlaceholder"
              visible: root.focusSelectedRow === null
              width: parent.width
              text: "Select a file or a folder to see its detailed information."
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              wrapMode: Text.WordWrap
              textFormat: Text.PlainText
            }

            Text {
              width: parent.width
              visible: root.focusSelectedRow !== null
              text: {
                const row = root.focusSelectedRow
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
              visible: root.focusSelectedRow !== null
              text: root.focusSelectedRow !== null ? root.focusSelectedRow.typeLabel : ""
              color: Ui.tint("foreground_1", 0.6)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              textFormat: Text.PlainText
            }

            Text {
              width: parent.width
              visible: root.focusTrashOpen && root.focusSelectedRow !== null
              text: root.focusSelectedRow !== null
                ? "From: " + String(root.focusSelectedRow.originalPath ?? "") : ""
              color: Ui.tint("foreground_1", 0.5)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideMiddle
              textFormat: Text.PlainText
            }

            Text {
              width: parent.width
              visible: root.focusSelectedRow !== null
                && root.focusSelectedRow.isSymlink === true
              text: "-> " + (root.focusSelectedRow !== null
                ? root.focusSelectedRow.target : "")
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

                  // Only the hovered row travels; leaving it glides the
                  // value back to its head instead of snapping.
                  HoverHandler { id: mediaRowHover }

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
                    id: mediaRowLabel

                    anchors.left: parent.left
                    anchors.leftMargin: 20
                    anchors.verticalCenter: parent.verticalCenter
                    text: mediaRow.modelData.label + ": "
                    color: Ui.tint("foreground_1", 0.68)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    textFormat: Text.PlainText
                  }
                  ScrollLabel {
                    anchors.left: mediaRowLabel.right
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    height: implicitHeight
                    // Long values travel on hover only (one row at a
                    // time, at its own pace); un-hovering glides the
                    // value back to its head. Parked, the value keeps
                    // the ordinary right elide so overflow reads at a
                    // glance.
                    scrolling: mediaRowHover.hovered
                    returnOnGateClose: true
                    idleElide: Text.ElideRight
                    text: mediaRow.modelData.value
                    color: Ui.tint("foreground_1", 0.68)
                    fontSize: Ui.fontXs
                    fontBold: false
                    opticalCenter: false
                    textFormat: Text.PlainText
                  }
                }
              }
            }
          }
        }

        // The compact layout's edge dwell reveals. Both edges share the same
        // panel reveal primitive: hover on the trigger arms the dwell timer,
        // and the panel slides over the listing without changing its space.
        DynamicPanelReveal {
          id: sidebarPanelReveal
          anchors.fill: parent
          z: 60
          side: "left"
          compact: root.compactLayout
          settled: root.compactReveal > 0.999
          requested: root.sidebarRequested
          inputBlocked: root._overlayInputBlocked
          menuOpen: root.menuOpen
          panelWidth: root.sidebarWidth
          layoutWidth: root.sidebarLayoutWidth
          triggerObjectName: "fileManagerLeftOverlayTrigger"
          glowObjectName: "fileManagerSidebarEdgeGlow"
        }
        DynamicPanelReveal {
          id: previewPanelReveal
          anchors.fill: parent
          z: 60
          side: "right"
          compact: root.compactLayout
          settled: root.compactReveal > 0.999
          requested: root.previewRequested
          inputBlocked: root._overlayInputBlocked
          menuOpen: root.menuOpen
          panelWidth: root.previewWidth
          layoutWidth: root.previewLayoutWidth
          triggerObjectName: "fileManagerRightOverlayTrigger"
          glowObjectName: "fileManagerPreviewEdgeGlow"
        }
      }

      // ------------------------------------------------------------ statusbar
      Rectangle {
        id: statusBar
        objectName: "fileManagerStatusBar"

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
        Text {
          anchors.left: parent.left
          anchors.leftMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          visible: root.focusListingPending || root.focusTrashOpen
          text: root.focusListingPending ? "Loading…"
            : root.focusRows.length + (root.focusRows.length === 1
              ? " item in the Trash" : " items in the Trash")
          color: Ui.tint("foreground_1", 0.58)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          textFormat: Text.PlainText
        }
        Row {
          id: statusLeftRow
          visible: !root.focusTrashOpen && !root.focusListingPending
          anchors.left: parent.left
          anchors.leftMargin: Ui.m
          anchors.right: root.focusSelectedCount > 0 ? selectedStatusModule.left : parent.right
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          spacing: 6
          Icon {
            objectName: "fileManagerStatusDirIcon"
            size: 12
            // A network location is a link, not a folder, but only here in the
            // status bar: rows, the sidebar and the path bar keep their own
            // file-network vocabulary.
            name: root._isRemoteUri(root.focusDir) ? "link" : "file-folder"
            colorKey: "foreground_1"
          }
          Text {
            text: root.focusStats.folders
              + (root.focusStats.folders === 1 ? " folder" : " folders")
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
            text: root.focusStats.files
              + (root.focusStats.files === 1 ? " file" : " files")
              + (root.focusStats.files > 0
                ? ": " + FilePickerModel.formatSize(root.focusStats.bytes) : "")
            color: Ui.tint("foreground_1", 0.58)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Text {
            visible: root.focusFreeBytes >= 0
            text: "|"
            color: Ui.tint("foreground_1", 0.22)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Icon {
            visible: root.focusFreeBytes >= 0
            size: 12
            name: "hard-drive"
            colorKey: "foreground_1"
          }
          Text {
            visible: root.focusFreeBytes >= 0
            text: "Free space: " + FilePickerModel.formatSize(root.focusFreeBytes)
            color: Ui.tint("foreground_1", 0.58)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Text {
            objectName: "fileManagerStatusOwnerSeparator"
            visible: root.focusDirOwner !== ""
            text: "|"
            color: Ui.tint("foreground_1", 0.22)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Icon {
            objectName: "fileManagerStatusOwnerIcon"
            visible: root.focusDirOwner !== ""
            size: 12
            name: "music-artist"
            colorKey: "foreground_1"
          }
          Text {
            objectName: "fileManagerStatusOwner"
            visible: root.focusDirOwner !== ""
            text: root.focusDirOwner
            color: Ui.tint("foreground_1", 0.58)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Text {
            visible: root.focusSearchOpen
            text: "|"
            color: Ui.tint("foreground_1", 0.22)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          Icon {
            visible: root.focusSearchOpen
            size: 12
            name: "search"
            colorKey: "foreground_1"
          }
          Text {
            // Streaming hits paint before the walk ends, so the count appears
            // with the first batch instead of waiting for the final reply.
            visible: root.focusSearchOpen
              && (!root.focusSearching || root.focusRows.length > 0)
            text: root.focusRows.length
              + (root.focusFiltering
                ? (root.focusRows.length === 1 ? " entry" : " entries")
                : (root.focusRows.length === 1 ? " result" : " results"))
            color: Ui.tint("accent", 0.75)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
        }
        Row {
          id: selectedStatusModule
          objectName: "fileManagerStatusSelection"
          readonly property real room: Math.max(0, content.width
            - statusLeftRow.implicitWidth - 3 * Ui.m)
          // Right-side modules carry no leading glyph, so their text gets
          // the width that glyph and its spacing used to reserve.
          readonly property real partWidth: Math.max(0,
            (room - Math.max(0, root.selectedStatusParts.length - 1) * 13)
            / Math.max(1, root.selectedStatusParts.length))
          width: Math.min(room, implicitWidth)
          anchors.right: root.focusSelectedCount > 0 && statusLoading.visible
            ? statusLoading.left : parent.right
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          spacing: 6
          clip: true
          visible: root.focusSelectedCount > 0

          Repeater {
            // Selection status has at most four parts. Keep the labels
            // mounted as live byte counts change.
            model: 4
            delegate: Row {
              id: statusPart
              required property int index
              readonly property var part: root.selectedStatusParts[index] ?? null
              visible: part !== null
              spacing: 6
              Text {
                objectName: statusPart.part !== null && index > 0 && statusPart.part.target !== true
                  ? "fileManagerStatusSeparator" : ""
                // The symlink target is a suffix of the filename, not a
                // second metadata column, so it gets no pipe before it.
                visible: objectName !== ""
                text: "|"
                color: Ui.tint("foreground_1", 0.22)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                textFormat: Text.PlainText
              }
              Text {
                objectName: statusPart.part === null ? "" : statusPart.part.target === true
                  ? "fileManagerStatusSelectedTarget" : index === 0 ? "fileManagerStatusSelectedLabel" : ""
                width: Math.min(implicitWidth, selectedStatusModule.partWidth)
                text: String(statusPart.part?.text ?? "")
                color: statusPart.part?.broken === true ? Ui.tint("red", 0.6)
                  : index === 0 ? Ui.tint("foreground_0", 0.78)
                  : Ui.tint("foreground_1", 0.58)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                font.italic: statusPart.part?.italic === true
                horizontalAlignment: Text.AlignRight
                elide: index === 0 || statusPart.part?.target === true
                  ? Text.ElideMiddle : Text.ElideRight
                textFormat: Text.PlainText
              }
            }
          }
        }

        BusySpinner {
          id: statusLoading
          objectName: "fileManagerStatusLoading"
          anchors.right: parent.right
          anchors.rightMargin: Ui.m
          anchors.verticalCenter: parent.verticalCenter
          size: 12
          colorKey: "foreground_1"
          // Folder loads and searches both report here. The spinner keeps
          // turning while the opacity eases out, then the rotation stops only
          // once the glyph is fully invisible.
          running: opacity > 0.001
          opacity: root.focusListingPending || root.loading || root.splitLoading
            || root.focusSearching || root._remotePathProbe !== "" ? 1 : 0
          visible: opacity > 0.001
          Behavior on opacity {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }
      }

      // The notice pile, anchored at the bottom-right corner above the status
      // bar: every card is placed from this point, upward, by its own `y`. The
      // newest card therefore sits at the bottom and the older ones move up as
      // the stack grows.
      Item {
        id: noticePile

        x: content.width - 16
        y: content.height - statusBar.height - 12
        width: 0
        height: 0

        ListModel {
          id: noticeRows
        }

        Component.onCompleted: root._seedNoticePile()

        Repeater {
          model: noticeRows

          // A holder carries the card and its elevation halo so the two move
          // together: the halo paints behind the card, as a sibling.
          delegate: Item {
            id: noticeHolder

            // A live ListModel role has to be read through `modelData`: a
            // `required property entry` receives nothing on this build.
            required property var modelData
            readonly property var entry: noticeHolder.modelData
            // The first layout learns the card's height at the same moment the
            // entry is placed; animating that frame would drop the card out of
            // the anchor instead of filling the bottom slot.
            property bool placed: false

            width: card.width
            height: card.height
            x: -width
            y: root._noticeY(noticeHolder.entry)
            Behavior on y {
              enabled: noticeHolder.placed && MotionPolicy.enabled
              NumberAnimation {
                duration: root.noticeMotionMs
                easing.type: Easing.OutQuint
              }
            }
            Component.onCompleted: Qt.callLater(function () { noticeHolder.placed = true })
            onHeightChanged: if (noticeHolder.entry) root._noteNoticeHeight(noticeHolder.entry, noticeHolder.height)

            SoftShadow { host: card; z: -1; opacity: card.opacity }

            OperationNotice {
              id: card
              entry: noticeHolder.entry
            }
          }
        }
      }

      component OperationNotice: FileManagerOperationToast {
        id: operationCard
        required property var entry

        readonly property var task: operationCard.entry ? operationCard.entry.task : null
        readonly property string slot: operationCard.entry ? operationCard.entry.slot : ""
        readonly property string fallbackMessage: operationCard.entry ? operationCard.entry.text : ""
        readonly property bool fallbackFailed: operationCard.entry ? operationCard.entry.failed : false
        readonly property bool needsPassword: operationCard.task?.retry !== undefined

        z: 60
        maxWidth: Math.max(0, content.width - 32)
        namePrefix: operationCard.slot === "archive" ? "fileManagerArchiveToast" : "fileManagerToast"
        // The entry keeps the content for the whole fade, so the last frame is
        // the notification the user was reading, not an empty card.
        active: operationCard.entry !== null && !operationCard.entry.leaving
        busy: operationCard.task?.running === true
        failed: operationCard.task
          ? operationCard.task.failed === true
          : operationCard.fallbackFailed === true
        cancelled: operationCard.task?.cancelled === true
        // The bar reports progress. A settled card has none left to report,
        // and a full bar under a finished label reads as work still running.
        showProgress: busy
        completion: root._operationFraction(operationCard.task)
        glyph: failed ? "circle-alert" : cancelled ? "xmark"
          : needsPassword ? "lock" : operationCard.task ? "check" : "info"
        message: operationCard.task ? (root._operationTitle(operationCard.task) || operationCard.fallbackMessage) : operationCard.fallbackMessage
        richMessage: root._operationTitleRich(operationCard.task)
        stats: root._accentCounts(root._operationStats(operationCard.task))
        summary: root._accentCounts(root._operationSummary(operationCard.task))
        showAction: needsPassword || FileManagerBackend.canCancelOperation(operationCard.task)
        actionEnabled: operationCard.task?.cancelling !== true
        actionIcon: needsPassword ? "key" : "xmark"
        actionTip: needsPassword ? "Enter archive password" : !actionEnabled ? "Stopping"
          : operationCard.slot === "archive" ? "Cancel archive operation" : "Cancel operation"
        onActionRequested: {
          if (needsPassword) root._openArchiveRetry()
          else FileManagerBackend.cancelOperation(operationCard.task)
        }

        onHoveredChanged: if (operationCard.entry) operationCard.entry.hovered = hovered

        // One dwell per card: it leaves on its own clock, and a pointer resting
        // on it pauses only that card, resuming in full when it leaves. A
        // prompt's dwell is 0 until the backend clears it.
        Timer {
          interval: Math.max(1, operationCard.entry ? operationCard.entry.dwellMs : 1)
          running: operationCard.entry !== null && operationCard.entry.settled
            && operationCard.entry.dwellMs > 0 && !operationCard.entry.hovered
            && !operationCard.entry.leaving
          onTriggered: root._releaseNotice(operationCard.entry)
        }
        // The card's own fade publishes no edge; this bounds the wait before
        // the entry leaves the stack and the cards above it close the gap.
        Timer {
          interval: root.noticeExitMs
          running: operationCard.entry !== null && operationCard.entry.leaving
          onTriggered: root._dropNotice(operationCard.entry)
        }
      }

      // A dragged entry keeps its real row identity under the pointer: the
      // same icon and filename the listing shows, plus the pending action.
      Rectangle {
        objectName: "fileManagerDragOverlay"
        // Stay mapped for the fade-out; the card keeps the last pointer
        // position because a drag reset never rewrites the content point.
        visible: root._dragActive || opacity > 0.001
        z: 94
        x: Math.min(content.width - width - 8,
          Math.max(8, root._dragContentX - width / 2))
        // Sit above the pointer: centered on it, the card hides the very
        // row it names. The gap keeps the cursor visible over the top edge.
        y: Math.max(8, root._dragContentY - height - Ui.m)
        width: Math.min(260, Math.max(190,
          Math.max(120, dragOverlayName.implicitWidth + 92)))
        height: 48
        radius: RoundingPolicy.radius
        color: Ui.solid("background_0")
        opacity: root._dragActive ? 0.96 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        border.width: 1
        border.color: root._bookmarkDragHot || root._dragDropPane !== ""
          || root._dragDropFolder !== ""
          ? Ui.tint("accent", 0.55) : Ui.tint("foreground_1", 0.2)
        Row {
          anchors.fill: parent
          anchors.leftMargin: Ui.m
          anchors.rightMargin: Ui.m
          spacing: Ui.s
          Icon {
            objectName: "fileManagerDragOverlayIcon"
            width: 26
            height: 26
            anchors.verticalCenter: parent.verticalCenter
            size: 26
            name: root._dragIcon
            colorKey: root._dragIsDir ? "accent" : "foreground_1"
          }
          Column {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width - 26 - Ui.s
            spacing: 1
            Text {
              id: dragOverlayName
              objectName: "fileManagerDragOverlayName"
              width: parent.width
              text: root._dragName !== "" ? root._dragName
                : root._dragPaths.length + " items"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: root.viewFont
              elide: Text.ElideMiddle
              textFormat: Text.PlainText
            }
            Text {
              width: parent.width
              text: root._dragDropPane !== "" || root._dragDropFolder !== ""
                ? root._dragLabel
                : root._bookmarkDragHot ? "Drop on Bookmarks"
                : root._dragPaths.length > 1
                  ? root._dragPaths.length + " items" : "Drag to the other pane"
              color: root._dragDropPane !== "" || root._dragDropFolder !== ""
                || root._bookmarkDragHot
                ? Ui.tint("accent", 0.85) : Ui.tint("foreground_1", 0.5)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideMiddle
              textFormat: Text.PlainText
            }
          }
        }
      }

      // -------------------------------------------------------------- prompts
      Rectangle {
        visible: root.promptReveal > 0.001
        opacity: root.promptReveal
        anchors.fill: parent
        color: "#7A000000"
        z: root.closePrompt === null ? 80 : 98
        MouseArea {
          anchors.fill: parent
          enabled: root.displayPromptOpen
          onClicked: root._dismissPrompt()
        }
      }

      Rectangle {
        id: promptCard
        visible: root.promptReveal > 0.001
        opacity: root.promptReveal
        scale: 0.97 + 0.03 * root.promptReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root.promptReveal) }
        anchors.centerIn: parent
        // Properties sizes itself to its longest fact, up to the window's
        // usable width. A value wider than that wraps instead of being elided,
        // and the height follows the taller rows.
        readonly property real maxCardWidth: Math.max(320, content.width - 80)
        readonly property real devicePageWidth: Math.min(760, Math.max(200, content.width - 24))
        readonly property real deviceFixedHeight: Ui.l * 2 + devicePromptHeading.implicitHeight
          + Ui.m * 2 + devicePromptButtons.height
        readonly property real deviceCardMaxHeight: Math.max(deviceFixedHeight, content.height - 32)
        readonly property real devicePageMaxHeight: Math.max(0, deviceCardMaxHeight - deviceFixedHeight)
        readonly property real widestPropertyValue: {
          let widest = promptValueMetrics.advanceWidth(
            String(root.displayPrompt.message ?? ""))
          const rows = root.displayPrompt.lines ?? []
          for (let i = 0; i < rows.length; i++)
            widest = Math.max(widest,
              promptValueMetrics.advanceWidth(String(rows[i].value ?? "")))
          return widest
        }
        width: root.displayPrompt.kind === "deviceProperties"
          ? devicePageWidth
          : root.displayPrompt.kind === "networkProperties"
            ? Math.min(560, content.width - 80)
            : root.displayPrompt.kind === "properties"
              ? Math.min(maxCardWidth, Math.max(400,
                  90 + Ui.s + widestPropertyValue + Ui.l * 2))
              : root.displayPrompt.kind === "fileConflict"
                ? Math.min(560, Math.max(440, content.width - 80))
                : 440
        height: root.displayPrompt.kind === "deviceProperties"
          ? deviceFixedHeight + Math.max(0, Math.min(devicePage.implicitHeight, devicePageMaxHeight))
          : promptColumn.implicitHeight + Ui.l * 2
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)
        z: root.closePrompt === null ? 81 : 99
        Behavior on height {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        MouseArea { anchors.fill: parent; enabled: root.displayPromptOpen }

        FontMetrics {
          id: promptValueMetrics
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }

        Column {
          id: promptColumn
          visible: root.displayPrompt.kind !== "deviceProperties"
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          anchors.margins: Ui.l
          spacing: Ui.m
          Text {
            width: parent.width
            text: String(root.displayPrompt.title ?? "")
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontCardTitle
            font.bold: true
            textFormat: root.displayPrompt.titleFormat === "rich" ? Text.RichText : Text.PlainText
          }
          Text {
            width: parent.width
            visible: String(root.displayPrompt.message ?? "") !== ""
            text: String(root.displayPrompt.message ?? "")
            color: Ui.tint("foreground_1", 0.7)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            wrapMode: Text.Wrap
            textFormat: root.displayPrompt.messageFormat === "rich" ? Text.RichText : Text.PlainText
          }
          Grid {
            id: promptLines
            objectName: "fileManagerPromptLines"
            width: parent.width
            columns: root.displayPrompt.kind === "deviceProperties"
              || root.displayPrompt.kind === "networkProperties" ? 2 : 1
            columnSpacing: Ui.m
            rowSpacing: root.displayPrompt.kind === "deviceProperties"
              || root.displayPrompt.kind === "networkProperties" ? Ui.s : 0
            Repeater {
              model: root.displayPrompt.lines ?? []
              delegate: Row {
                required property var modelData
                readonly property real labelWidth:
                  root.displayPrompt.kind === "deviceProperties" ? 120
                    : root.displayPrompt.kind === "networkProperties" ? 100 : 90
                width: root.displayPrompt.kind === "deviceProperties"
                  || root.displayPrompt.kind === "networkProperties"
                  ? (promptLines.width - promptLines.columnSpacing) / 2
                  : promptLines.width
                spacing: Ui.s
                Text {
                  width: parent.labelWidth
                  text: modelData.label
                  color: Ui.tint("foreground_1", 0.55)
                  font.family: Ui.fontFamily
                  font.pixelSize: Ui.fontXs
                  textFormat: Text.PlainText
                }
                Row {
                  width: parent.width - parent.labelWidth - parent.spacing
                  spacing: 4
                  Text {
                    objectName: "fileManagerPromptLineValue"
                    width: Math.max(0, parent.width - (promptLineSuffix.visible
                      ? promptLineSuffix.implicitWidth + parent.spacing : 0))
                    text: String(modelData.value ?? "")
                    color: modelData.error === true
                      ? Ui.solid("red") : Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    wrapMode: Text.WrapAnywhere
                    textFormat: Text.PlainText
                  }
                  Text {
                    id: promptLineSuffix
                    objectName: "fileManagerPromptLineSuffix"
                    visible: String(modelData.suffix ?? "") !== ""
                    text: String(modelData.suffix ?? "")
                    color: modelData.error === true
                      ? Ui.tint("red", 0.9) : Ui.tint("foreground_1", 0.7)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    font.italic: true
                    textFormat: Text.PlainText
                  }
                }
              }
            }
          }
          // Below the read-only facts: the two properties that are actually
          // editable, each applied through the backend's existing mutation
          // lane and reflected from its reply.
          Divider {
            objectName: "fileManagerPropertiesSeparator"
            width: parent.width
            visible: root.displayPrompt.kind === "properties"
              && root.displayPrompt.editable === true
          }

          Column {
            objectName: "fileManagerPropertiesEditor"
            visible: root.displayPrompt.kind === "properties"
              && root.displayPrompt.editable === true
            width: parent.width
            spacing: Ui.s

            Row {
              width: parent.width
              height: 24
              spacing: Ui.s

              Text {
                width: 90
                height: parent.height
                verticalAlignment: Text.AlignVCenter
                text: "Executable"
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                textFormat: Text.PlainText
              }

              Item {
                id: executableBox
                width: 16
                height: parent.height
                // The reason lives in the tooltip, not in a line that appears
                // and disappears: a row that grows when a folder is opened
                // would move the buttons under the pointer.
                opacity: root.displayPrompt.supportsExecutable === true ? 1 : 0.45

                CheckBox {
                  anchors.centerIn: parent
                  objectName: "fileManagerPropertiesExecutable"
                  size: 15
                  checked: root.displayPrompt.executable === true
                }
                HoverHandler { id: executableHover }
                MouseArea {
                  anchors.fill: parent
                  enabled: root.displayPrompt.supportsExecutable === true
                    && root.displayPrompt.busy !== true
                  cursorShape: Qt.ArrowCursor
                  onClicked: root._setPropertiesExecutable(
                    root.displayPrompt.executable !== true)
                }
                ToolTip {
                  anchorItem: executableBox
                  text: String(root.displayPrompt.executableReason ?? "")
                  open: executableHover.hovered
                    && String(root.displayPrompt.executableReason ?? "") !== ""
                  side: "bottom"
                  maxWidth: 260
                }
              }

              // The checkbox is meaningless without its consequence spelled
              // out; the row keeps a fixed height so the hint never moves the
              // buttons under the pointer.
              Text {
                objectName: "fileManagerPropertiesExecutableHint"
                width: Math.max(0, parent.width - 90 - executableBox.width
                  - parent.spacing * 2)
                height: parent.height
                verticalAlignment: Text.AlignVCenter
                text: "Allow this file to run as a program"
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }
            }

          }

          InputField {
            id: promptField
            objectName: "fileManagerPromptField"
            visible: root.displayPrompt.input === true
            width: parent.width
            height: 34
            placeholder: String(root.displayPrompt.placeholder ?? "")
            leadingIcon: String(root.displayPrompt.icon ?? "")
            echoMode: root.displayPrompt.sensitive === true ? TextInput.Password : TextInput.Normal
            sensitive: root.displayPrompt.sensitive === true
            revealable: root.displayPrompt.sensitive === true
            capsActive: root.displayPrompt.sensitive === true && root.capsOn
            fieldColor: Ui.solid("background_0")
            value: root.promptValue
            onEdited: (text) => { root.promptValue = text }
            onAccepted: root._promptAccept()
            onEscaped: root._dismissPrompt()
            onCapsToggled: root.capsToggleRequested()
          }
          Row {
            id: promptButtons
            readonly property int visibleCount: {
              let count = 0
              for (let i = 0; i < children.length; i++) {
                if (children[i] && children[i].visible === true) count += 1
              }
              return count
            }
            readonly property real buttonWidth: Math.max(0,
              (width - spacing * Math.max(0, visibleCount - 1))
                / Math.max(1, visibleCount))
            width: parent.width
            spacing: Ui.s
            layoutDirection: Qt.RightToLeft
            Button {
              objectName: "fileManagerPromptAccept"
              width: promptButtons.buttonWidth
              height: 28
              variant: root.displayPrompt.danger === true ? "outline" : "primary"
              danger: root.displayPrompt.danger === true
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: String(root.displayPrompt.accept ?? "OK")
              visible: root.displayPrompt.kind !== "executable"
                || root.displayPrompt.binary === true
              enabled: root.displayPrompt.kind === "fileConflict" ? root._validConflictName(root.promptValue)
                : root.displayPrompt.input !== true || root.promptValue.trim() !== ""
              onClicked: root._promptAccept()
            }
            Button {
              objectName: "fileManagerExecutableOpenText"
              visible: root.displayPrompt.kind === "executable"
                && root.displayPrompt.binary !== true
              width: promptButtons.buttonWidth
              height: 28
              variant: "primary"
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: "Open as text"
              onClicked: root._openExecutableAsText()
            }
            Button {
              objectName: "fileManagerExecutableRun"
              visible: root.displayPrompt.kind === "executable"
              width: promptButtons.buttonWidth
              height: 28
              variant: "outline"
              danger: true
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: "Execute"
              onClicked: root._executeExecutable()
            }
            // Properties puts its path action immediately before Close, in
            // the same action row every other prompt uses.
            Button {
              objectName: "fileManagerPropertiesCopyPath"
              visible: root.displayPrompt.kind === "properties"
              width: promptButtons.buttonWidth
              height: 28
              label: "Copy path"
              variant: "outline"
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              onClicked: root._copyPropertiesPath()
            }
            Button {
              width: promptButtons.buttonWidth
              height: 28
              variant: "outline"
              danger: true
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: "Overwrite all"
              objectName: "fileManagerPromptOverwriteAll"
              visible: root.displayPrompt.kind === "fileConflict"
                && root.displayPrompt.allowOverwriteAll === true
              onClicked: root._resolveFileConflict(true, true)
            }
            Button {
              width: promptButtons.buttonWidth
              height: 28
              variant: "outline"
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: "Overwrite"
              objectName: "fileManagerPromptOverwrite"
              visible: root.displayPrompt.kind === "fileConflict" && root.displayPrompt.allowOverwrite === true
              onClicked: root._resolveFileConflict(true)
            }
            Button {
              width: promptButtons.buttonWidth
              height: 28
              variant: "outline"
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: "Skip"
              objectName: "fileManagerPromptSkip"
              visible: root.displayPrompt.kind === "fileConflict" && root.displayPrompt.allowSkip === true
              onClicked: root._skipFileConflict()
            }
            Button {
              width: promptButtons.buttonWidth
              height: 28
              variant: "outline"
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: root.displayPrompt.cancel ?? (root.displayPrompt.kind === "properties"
                || root.displayPrompt.kind === "deviceProperties"
                || root.displayPrompt.kind === "networkProperties" ? "Close" : "Cancel")
              visible: root.displayPrompt.kind !== "properties"
                && root.displayPrompt.kind !== "deviceProperties"
                && root.displayPrompt.kind !== "networkProperties"
                && !(root.displayPrompt.kind === "executable"
                  && root.displayPrompt.binary === true)
              onClicked: root._dismissPrompt()
            }
          }
        }

        // Disk properties is a single scrollable page with two stacked
        // sections. The Close button lives in the footer below the Flickable,
        // outside the scroll area, so it stays reachable in a small window.
        Column {
          id: devicePromptColumn
          visible: root.displayPrompt.kind === "deviceProperties"
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.bottom: parent.bottom
          anchors.margins: Ui.l
          spacing: Ui.m

          Column {
            id: devicePromptHeading
            width: parent.width
            spacing: Ui.s

            Text {
              objectName: "fileManagerDevicePropertiesTitle"
              width: parent.width
              text: root._devicePropertiesTitleHtml()
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontCardTitle
              font.bold: true
              elide: Text.ElideRight
              textFormat: Text.StyledText
            }
          }

          Item {
            id: devicePageArea
            width: parent.width
            height: Math.max(0, devicePromptColumn.height - devicePromptHeading.height
              - devicePromptButtons.height - devicePromptColumn.spacing * 2)

            Flickable {
              id: devicePageFlickable
              objectName: "fileManagerDevicePropertiesPage"
              anchors.fill: parent
              contentWidth: width
              contentHeight: devicePage.implicitHeight
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              flickableDirection: Flickable.VerticalFlick

              Column {
                id: devicePage
                width: devicePageFlickable.width - 10
                spacing: 0

              SettingsSection {
                objectName: "fileManagerSettingsSectionHeader"
                labelObjectName: "fileManagerSettingsSectionTitle"
                ruleObjectName: "fileManagerSettingsSectionRule"
                text: "GENERAL"
                air: Ui.l
              }
              Item { width: 1; height: Ui.m }

              Grid {
                id: deviceFactsGrid
                objectName: "fileManagerDevicePropertiesLines"
                width: parent.width
                columns: width >= 500 ? 2 : 1
                columnSpacing: Ui.m
                rowSpacing: Ui.s

                Repeater {
                  model: root.displayPrompt.lines ?? []
                  delegate: Row {
                    id: deviceFactRow
                    required property var modelData
                    readonly property real cellWidth: deviceFactsGrid.columns === 2
                      ? (deviceFactsGrid.width - deviceFactsGrid.columnSpacing) / 2
                      : deviceFactsGrid.width
                    readonly property real labelWidth:
                      Math.min(120, Math.round(cellWidth * 0.36))
                    width: cellWidth
                    spacing: Ui.s

                    Text {
                      width: deviceFactRow.labelWidth
                      text: String(modelData.label ?? "")
                      color: Ui.tint("foreground_1", 0.55)
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontXs
                      elide: Text.ElideRight
                      textFormat: Text.PlainText
                    }
                    Text {
                      objectName: "fileManagerDevicePropertyValue"
                      width: Math.max(0, deviceFactRow.width
                        - deviceFactRow.labelWidth - deviceFactRow.spacing)
                      text: String(modelData.value ?? "")
                      color: modelData.error === true
                        ? Ui.solid("red") : Ui.solid("foreground_0")
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontXs
                      wrapMode: Text.WrapAnywhere
                      textFormat: Text.PlainText
                    }
                  }
                }
              }

              Item { width: 1; height: Ui.l }

              SettingsSection {
                objectName: "fileManagerSettingsSectionHeader"
                labelObjectName: "fileManagerSettingsSectionTitle"
                ruleObjectName: "fileManagerSettingsSectionRule"
                text: "DRIVE HEALTH"
                air: Ui.l
                statusObjectName: "fileManagerDeviceHealthStatus"
                statusText: root._deviceHealthStatusLabel()
                statusColor: root._deviceHealthStatusColor()
                statusTooltip: root._deviceHealthStatusMessage()
                statusToolTipObjectName: "fileManagerDeviceHealthStatusTip"
              }
              Item { width: 1; height: Ui.m }

              Column {
                objectName: "fileManagerDeviceHealthSection"
                width: parent.width
                spacing: 0

                Grid {
                  id: deviceHealthMetricsGrid
                  objectName: "fileManagerDeviceHealthMetrics"
                  visible: root._deviceHealthMetricsSource().length > 0
                  width: parent.width
                  columns: width >= 420 ? 2 : 1
                  columnSpacing: Ui.m
                  rowSpacing: Ui.s

                  Repeater {
                    model: root._deviceHealthMetricsSource()
                    delegate: Row {
                      id: deviceHealthMetricRow
                      required property var modelData
                      readonly property real cellWidth: deviceHealthMetricsGrid.columns === 2
                        ? (deviceHealthMetricsGrid.width - deviceHealthMetricsGrid.columnSpacing) / 2
                        : deviceHealthMetricsGrid.width
                      readonly property real labelWidth:
                        Math.min(132, Math.round(cellWidth * 0.46))
                      width: cellWidth
                      spacing: Ui.s

                      Text {
                        width: deviceHealthMetricRow.labelWidth
                        text: String(modelData.label ?? "")
                        color: Ui.tint("foreground_1", 0.55)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                        elide: Text.ElideRight
                        textFormat: Text.PlainText
                      }
                      Text {
                        objectName: "fileManagerDeviceHealthMetricValue_" + String(modelData.id ?? "")
                        width: Math.max(0, deviceHealthMetricRow.width
                          - deviceHealthMetricRow.labelWidth - deviceHealthMetricRow.spacing)
                        text: root._deviceHealthMetricText(modelData)
                        color: modelData.value === null || modelData.value === undefined
                          ? Ui.tint("foreground_1", 0.45) : Ui.solid("foreground_0")
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                        wrapMode: Text.WrapAnywhere
                        textFormat: Text.PlainText
                      }
                    }
                  }
                }

                Item {
                  width: 1
                  height: Ui.l
                  visible: root._deviceHealthMetricsSource().length > 0
                }

                SettingsSection {
                  id: deviceHealthAttributesHeading
                  objectName: "fileManagerDeviceHealthAttributesHeader"
                  labelObjectName: "fileManagerDeviceHealthAttributesTitle"
                  ruleObjectName: "fileManagerDeviceHealthAttributesRule"
                  text: "SMART ATTRIBUTES"
                  air: Ui.l

                  trailingComponent: Component {
                    Button {
                      id: healthRefreshButton
                      objectName: "fileManagerDeviceHealthRefresh"
                      height: Math.max(16, Math.round(
                        deviceHealthAttributesHeading.titleHeight + 6))
                      implicitHeight: height
                      padH: Ui.s
                      variant: "outline"
                      animationsEnabled: MotionPolicy.enabled
                        && root.promptReveal >= 0.999
                      label: root._deviceHealthRefreshing ? "Refreshing…" : "Refresh"
                      enabled: root._deviceHealthCanRefresh()
                      onClicked: root._refreshDeviceHealth()
                    }
                  }
                }
                Item { width: 1; height: Ui.m }

                Column {
                  objectName: "fileManagerDeviceHealthAttributes"
                  visible: String(root._deviceHealth.state ?? "") === "ok"
                  width: parent.width
                  spacing: Ui.s

                  Text {
                    visible: root._deviceHealthDetailError !== ""
                    width: parent.width
                    text: root._deviceHealthDetailError
                    color: Ui.solid("red")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    wrapMode: Text.Wrap
                    textFormat: Text.PlainText
                  }
                  Text {
                    visible: root._deviceHealthDetailError === ""
                      && !root._deviceHealthDetailsLoaded
                    width: parent.width
                    text: "Reading SMART attributes…"
                    color: Ui.tint("foreground_1", 0.55)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    textFormat: Text.PlainText
                  }
                  Text {
                    visible: root._deviceHealthDetailError === ""
                      && root._deviceHealthDetailsLoaded
                      && root._deviceHealthAttributes.length === 0
                    width: parent.width
                    text: "No SMART attributes reported."
                    color: Ui.tint("foreground_1", 0.55)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontXs
                    textFormat: Text.PlainText
                  }
                  Grid {
                    id: deviceHealthAttributesGrid
                    objectName: "fileManagerDeviceHealthAttributesList"
                    visible: root._deviceHealthDetailsLoaded
                      && root._deviceHealthAttributes.length > 0
                    width: parent.width
                    columns: width >= 420 ? 2 : 1
                    columnSpacing: Ui.m
                    rowSpacing: Ui.s

                    Repeater {
                      model: root._deviceHealthAttributes
                      delegate: Rectangle {
                        id: attributeCell
                        required property var modelData
                        readonly property real cellWidth:
                          deviceHealthAttributesGrid.columns === 2
                            ? (deviceHealthAttributesGrid.width
                              - deviceHealthAttributesGrid.columnSpacing) / 2
                            : deviceHealthAttributesGrid.width
                        width: cellWidth
                        height: Math.max(attributeTitle.implicitHeight,
                          attributeValue.implicitHeight)
                        radius: RoundingPolicy.radius
                        color: modelData.failing === true
                          ? Ui.tint("red", 0.10) : "transparent"

                        Row {
                          id: attributeRow
                          anchors.left: parent.left
                          anchors.right: parent.right
                          anchors.verticalCenter: parent.verticalCenter
                          anchors.leftMargin: Ui.s
                          anchors.rightMargin: Ui.s
                          spacing: Ui.s

                          Text {
                            id: attributeTitle
                            width: Math.max(0, attributeCell.width - attributeValue.width
                              - attributeRow.spacing - Ui.s * 2)
                            text: root._deviceHealthAttributeTitle(modelData)
                            color: modelData.failing === true
                              ? Ui.solid("red") : Ui.tint("foreground_1", 0.55)
                            font.family: Ui.fontFamily
                            font.pixelSize: Ui.fontXs
                            elide: Text.ElideRight
                            textFormat: Text.PlainText
                          }
                          Text {
                            id: attributeValue
                            width: Math.min(160, Math.max(56,
                              attributeCell.width * 0.4))
                            horizontalAlignment: Text.AlignRight
                            text: root._deviceHealthAttributePrimary(modelData)
                            color: modelData.failing === true
                              ? Ui.solid("red") : Ui.solid("foreground_0")
                            font.family: Ui.fontFamily
                            font.pixelSize: Ui.fontXs
                            wrapMode: Text.WrapAnywhere
                            textFormat: Text.PlainText
                          }
                        }
                      }
                    }
                  }
                }
              }
            }
          }

            ScrollBar {
              objectName: "fileManagerDevicePropertiesScrollBar"
              flickable: devicePageFlickable
              anchors.right: parent.right
              anchors.rightMargin: 2
              anchors.top: parent.top
              anchors.topMargin: Ui.s
              anchors.bottom: parent.bottom
              anchors.bottomMargin: Ui.s
              thickness: 3
              margin: 2
            }
          }

          Row {
            id: devicePromptButtons
            width: parent.width
            height: 28
            layoutDirection: Qt.RightToLeft
            spacing: Ui.s

            Button {
              objectName: "fileManagerDevicePropertiesClose"
              width: parent.width
              height: 28
              variant: "primary"
              animationsEnabled: MotionPolicy.enabled && root.promptReveal >= 0.999
              label: "Close"
              onClicked: root._dismissPrompt()
            }
          }
        }
      }

      // --------------------------------------------------------- bookmark editor
      Rectangle {
        visible: root.bookmarkEditReveal > 0.001
        opacity: root.bookmarkEditReveal
        anchors.fill: parent
        color: "#7A000000"
        z: 84
        MouseArea {
          anchors.fill: parent
          enabled: root.bookmarkEditOpen
          onClicked: root._closeBookmarkEditor()
        }
      }

      Rectangle {
        id: bookmarkEditCard
        objectName: "fileManagerBookmarkDialog"
        visible: root.bookmarkEditReveal > 0.001
        opacity: root.bookmarkEditReveal
        scale: 0.97 + 0.03 * root.bookmarkEditReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root.bookmarkEditReveal) }
        anchors.centerIn: parent
        width: Math.min(460, content.width - 80)
        height: bookmarkEditColumn.implicitHeight + Ui.l * 2
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)
        z: 85
        Behavior on height {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        MouseArea { anchors.fill: parent; enabled: root.bookmarkEditOpen }

        Column {
          id: bookmarkEditColumn
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          anchors.margins: Ui.l
          spacing: Ui.s

          Text {
            objectName: "fileManagerBookmarkDialogTitle"
            width: parent.width
            text: "Edit Bookmark"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontCardTitle
            font.bold: true
            textFormat: Text.PlainText
          }
          Item { width: 1; height: 4 }

          InputField {
            id: bookmarkPathField
            objectName: "fileManagerBookmarkPath"
            width: parent.width
            height: 34
            placeholder: "/home/you/Documents"
            leadingIcon: "file-folder"
            fieldColor: Ui.solid("background_0")
            invalid: root._bookmarkPathInvalid(root.bookmarkEditPath)
            value: root.bookmarkEditPath
            onEdited: (text) => {
              root.bookmarkEditPath = text
              root.bookmarkEditError = ""
            }
            onAccepted: root._submitBookmarkEditor()
            onEscaped: root._closeBookmarkEditor()
          }

          InputField {
            id: bookmarkNameField
            objectName: "fileManagerBookmarkName"
            width: parent.width
            height: 34
            placeholder: "Name (optional)"
            leadingIcon: "pencil"
            fieldColor: Ui.solid("background_0")
            value: root.bookmarkEditLabel
            onEdited: (text) => {
              root.bookmarkEditLabel = text
              root.bookmarkEditError = ""
            }
            onAccepted: root._submitBookmarkEditor()
            onEscaped: root._closeBookmarkEditor()
          }

          Text {
            objectName: "fileManagerBookmarkNameHint"
            width: parent.width
            text: "Leave the name empty to use the folder name."
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            wrapMode: Text.Wrap
            textFormat: Text.PlainText
          }

          Text {
            objectName: "fileManagerBookmarkError"
            width: parent.width
            visible: root.bookmarkEditError !== ""
            text: root.bookmarkEditError
            color: Ui.solid("red")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            wrapMode: Text.Wrap
            textFormat: Text.PlainText
          }

          Row {
            width: parent.width
            spacing: Ui.s
            layoutDirection: Qt.RightToLeft
            Button {
              objectName: "fileManagerBookmarkAccept"
              height: 28
              variant: "primary"
              animationsEnabled: MotionPolicy.enabled && root.bookmarkEditReveal >= 0.999
              label: "Save"
              enabled: String(root.bookmarkEditPath ?? "").trim() !== ""
                && !root._bookmarkPathInvalid(root.bookmarkEditPath)
              onClicked: root._submitBookmarkEditor()
            }
            Button {
              objectName: "fileManagerBookmarkCancel"
              height: 28
              variant: "outline"
              animationsEnabled: MotionPolicy.enabled && root.bookmarkEditReveal >= 0.999
              label: "Cancel"
              onClicked: root._closeBookmarkEditor()
            }
          }
        }
      }

      // ---------------------------------------------------------- network dialog
      Rectangle {
        visible: root.networkDialogReveal > 0.001
        opacity: root.networkDialogReveal
        anchors.fill: parent
        color: "#7A000000"
        z: 82
        MouseArea {
          anchors.fill: parent
          enabled: root.networkDialogOpen
          onClicked: root._closeNetworkDialog()
        }
      }

      Rectangle {
        id: networkDialogCard
        objectName: "fileManagerNetworkDialog"
        visible: root.networkDialogReveal > 0.001
        opacity: root.networkDialogReveal
        scale: 0.97 + 0.03 * root.networkDialogReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root.networkDialogReveal) }
        anchors.centerIn: parent
        width: Math.min(500, content.width - 80)
        height: networkDialogColumn.implicitHeight + Ui.l * 2
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)
        z: 83
        Behavior on height {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        MouseArea { anchors.fill: parent; enabled: root.networkDialogOpen }

        Column {
          id: networkDialogColumn
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          anchors.margins: Ui.l
          spacing: Ui.s

          Text {
            objectName: "fileManagerNetworkDialogTitle"
            width: parent.width
            text: root.networkDialogMode === "add" ? "Add Network Drive"
              : root.networkDialogMode === "edit" ? "Edit"
              : "Connect to " + root._locationName(root.networkDraftUri)
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontCardTitle
            font.bold: true
            textFormat: Text.PlainText
          }
          Item {
            width: 1
            height: 4
          }
          Text {
            width: parent.width
            visible: root.networkDialogMode === "auth"
            text: String(root.networkDraftUri ?? "")
            color: Ui.tint("foreground_1", 0.7)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
            elide: Text.ElideMiddle
            textFormat: Text.PlainText
          }

          InputField {
            id: networkLabelField
            objectName: "fileManagerNetworkName"
            visible: root.networkDialogMode !== "auth"
            width: parent.width
            height: 34
            placeholder: "Name (optional)"
            leadingIcon: "pencil"
            fieldColor: Ui.solid("background_0")
            value: root.networkDraftLabel
            onEdited: (text) => { root.networkDraftLabel = text }
            onAccepted: root._submitNetworkDialog()
            onEscaped: root._closeNetworkDialog()
          }
          InputField {
            id: networkUriField
            objectName: "fileManagerNetworkAddress"
            visible: root.networkDialogMode !== "auth"
            width: parent.width
            height: 34
            placeholder: NetworkProtocols.exampleAt(root._networkExampleIndex)
            // The rotating hint is the only text in this dialog that moves
            // on its own. A slower slide keeps it legible while the 2s beat
            // between changes stays the owner timer's.
            ghostSwapDuration: Ui.slowMs
            leadingIcon: "file-network"
            fieldColor: Ui.solid("background_0")
            invalid: root._networkAddressInvalid(root.networkDraftUri)
            value: root.networkDraftUri
            onEdited: (text) => { root.networkDraftUri = text }
            onAccepted: root._submitNetworkDialog()
            onEscaped: root._closeNetworkDialog()
          }
          InputField {
            id: networkUserField
            objectName: "fileManagerNetworkUsername"
            width: parent.width
            height: 34
            placeholder: "Username (optional)"
            leadingIcon: "user-artist"
            fieldColor: Ui.solid("background_0")
            value: root.networkDraftUsername
            onEdited: (text) => { root.networkDraftUsername = text }
            onAccepted: root._submitNetworkDialog()
            onEscaped: root._closeNetworkDialog()
          }
          InputField {
            id: networkPasswordField
            objectName: "fileManagerNetworkPassword"
            width: parent.width
            height: 34
            placeholder: "Password or key passphrase (optional)"
            leadingIcon: "key"
            echoMode: TextInput.Password
            sensitive: true
            revealable: true
            capsActive: root.capsOn
            fieldColor: Ui.solid("background_0")
            value: root.networkDraftPassword
            onEdited: (text) => { root.networkDraftPassword = text }
            onAccepted: root._submitNetworkDialog()
            onEscaped: root._closeNetworkDialog()
            onCapsToggled: root.capsToggleRequested()
          }
          Text {
            width: parent.width
            text: "Passwords are not saved."
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            wrapMode: Text.Wrap
            textFormat: Text.PlainText
          }
          Text {
            width: parent.width
            visible: root.networkDialogError !== ""
            text: root.networkDialogError
            color: Ui.solid("red")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            wrapMode: Text.Wrap
            textFormat: Text.PlainText
          }
          Row {
            width: parent.width
            spacing: Ui.s
            layoutDirection: Qt.RightToLeft
            Button {
              objectName: "fileManagerNetworkAccept"
              height: 28
              variant: "primary"
              animationsEnabled: MotionPolicy.enabled && root.networkDialogReveal >= 0.999
              label: root.networkDialogMode === "edit" ? "Save" : "Connect"
              enabled: root._isRemoteUri(root.networkDraftUri)
              onClicked: root._submitNetworkDialog()
            }
            Button {
              objectName: "fileManagerNetworkCancel"
              height: 28
              variant: "outline"
              animationsEnabled: MotionPolicy.enabled && root.networkDialogReveal >= 0.999
              label: "Cancel"
              onClicked: root._closeNetworkDialog()
            }
          }
        }
      }

      // --------------------------------------------------------------- settings
      // A smaller heading inside a section: the view switches under
      // THUMBNAILS and the startup choices sit under a quieter label without
      // a rule of their own.
      component SettingsSubtitle: Item {
        id: subtitle
        property string text: ""
        width: parent ? parent.width : 0
        height: Math.max(1, subtitleLabel.implicitHeight) + Ui.s / 2

        Text {
          id: subtitleLabel
          objectName: "fileManagerSettingsSubtitle"
          anchors.left: parent.left
          anchors.bottom: parent.bottom
          color: Ui.tint("foreground_1", 0.5)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          font.bold: true
          font.letterSpacing: 0.8
          text: subtitle.text
          textFormat: Text.PlainText
        }
      }

      // A radio row, not the shared CheckBox: an exclusive choice with a
      // square checkmark reads as multi-select.
      component SettingsChoice: Rectangle {
        id: choice

        property string mode: ""
        property string choiceLabel: ""
        property string detail: ""
        readonly property bool selected:
          String(root.prefs.startupMode ?? "last") === choice.mode

        objectName: "fileManagerStartupChoice_" + choice.mode
        width: parent ? parent.width : 0
        height: choice.detail !== "" ? 38 : 30
        radius: RoundingPolicy.radius
        color: "transparent"

        Row {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: Ui.s

          Item {
            width: 16
            height: 16
            anchors.verticalCenter: parent.verticalCenter
            Rectangle {
              objectName: "fileManagerStartupChoiceRing_" + choice.mode
              anchors.centerIn: parent
              width: 14
              height: 14
              radius: 7
              color: "transparent"
              border.width: 1
              border.color: choice.selected
                ? Ui.solid("accent") : Ui.tint("foreground_1", 0.45)
              // An even dot inside an even ring keeps both centres on the
              // same pixel column and row instead of relying on a half-pixel
              // antialiased edge to look centred.
              Rectangle {
                objectName: "fileManagerStartupChoiceDot_" + choice.mode
                anchors.centerIn: parent
                width: 6
                height: 6
                radius: 3
                opacity: choice.selected ? 1 : 0
                color: Ui.solid("accent")
                Behavior on opacity {
                  enabled: MotionPolicy.enabled
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }
              }
            }
          }

          Column {
            width: parent.width - 16 - parent.spacing
            spacing: 1
            Text {
              width: parent.width
              text: choice.choiceLabel
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }
            Text {
              width: parent.width
              visible: choice.detail !== ""
              text: choice.detail
              color: Ui.tint("foreground_1", 0.5)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }
          }
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.ArrowCursor
          onClicked: root._setStartupMode(choice.mode)
        }
      }

      component SettingsThumbnailToggle: Rectangle {
        id: setting
        required property string preference
        required property string label
        property string lead: "Show thumbnails for"
        property string tail: ""
        property string subtext: ""
        width: parent.width
        // The label and its subtext stay inside one row slot, so the toggle
        // lines up with the two-line copy the way a MenuLib row does. The
        // slot is two lines plus one small inset, not a card-sized band.
        height: setting.subtext !== "" ? 34 : 24
        radius: RoundingPolicy.radius
        color: "transparent"

        Column {
          anchors.left: parent.left
          anchors.leftMargin: Ui.s
          anchors.right: thumbnailToggle.left
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          spacing: 1

          Row {
            objectName: "fileManagerSettingsThumbnailLabel_" + setting.preference
            width: parent.width
            spacing: 4
            clip: true

            Text {
              objectName: "fileManagerSettingsThumbnailPrefix"
              anchors.verticalCenter: parent.verticalCenter
              text: setting.lead
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              textFormat: Text.PlainText
            }
            Text {
              objectName: "fileManagerSettingsThumbnailType"
              anchors.verticalCenter: parent.verticalCenter
              text: setting.label
              color: Ui.solid("accent")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              textFormat: Text.PlainText
            }
            Text {
              objectName: "fileManagerSettingsThumbnailTail"
              anchors.verticalCenter: parent.verticalCenter
              text: setting.tail
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              textFormat: Text.PlainText
            }
          }

          Text {
            objectName: "fileManagerSettingsThumbnailSubtext_" + setting.preference
            width: parent.width
            text: setting.subtext
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            elide: Text.ElideRight
            textFormat: Text.PlainText
          }
        }

        Toggle {
          id: thumbnailToggle
          objectName: "fileManagerSettingsToggle_" + setting.preference
          anchors.right: parent.right
          anchors.rightMargin: Ui.s
          anchors.verticalCenter: parent.verticalCenter
          checked: root.prefs[setting.preference] === true
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root.controller.app.setPref(setting.preference, checked)
        }

      }

      SettingsCard {
        id: settingsCard
        anchors.fill: parent
        z: 86
        opened: root.settingsOpen
        titleText: "Settings"
        scrimObjectName: "fileManagerSettingsScrim"
        cardObjectName: "fileManagerSettings"
        scrollObjectName: "fileManagerSettingsScroll"
        onCloseRequested: root._closeSettings()
        footerComponent: Component {
          Button {
            objectName: "fileManagerSettingsDone"
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            height: 28
            variant: "primary"
            animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
            label: "Done"
            onClicked: root._closeSettings()
          }
        }


        SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "GENERAL" }

        SettingsNavRow {
          objectName: "fileManagerSettingsDiagnosticsRow"
          title: "Diagnostics"
          onActivated: root._openDiagnostics()
        }

        // The two general actions are separate rows; this small gap keeps
        // them from reading as one control without making the page loose.
        Item {
          objectName: "fileManagerSettingsGeneralGap"
          width: parent.width
          height: Ui.s
        }

        SettingsActionRow {
          objectName: "fileManagerSettingsClearThumbnailCache"
          title: "Clear thumbnail cache"
          valueText: root.thumbnailCacheBytes >= 0
            ? "(" + FilePickerModel.formatSize(root.thumbnailCacheBytes) + ")" : ""
          valueObjectName: "fileManagerThumbnailCacheSize"
          buttonLabel: root.thumbnailCacheBusy ? "Clearing…" : "Clear"
          buttonObjectName: "fileManagerClearThumbnailCacheButton"
          danger: true
          busy: root.thumbnailCacheBusy
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onActivated: root._clearThumbnailCache()
        }

        SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "VIEW" }

        SettingsToggleRow {
          objectName: "fileManagerSettingsHiddenFilesRow"
          checkedValue: root.focusShowHidden
          title: "Show hidden files"
          subtext: "Show dotfiles and hidden entries"
          subtextObjectName: "fileManagerSettingsHiddenFilesSubtext"
          toggleObjectName: "fileManagerSettingsHiddenFilesToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root._setHiddenShown(checked)
        }

        SettingsToggleRow {
          objectName: "fileManagerSettingsSidebarRow"
          checkedValue: root.prefs.sidebarOpen === true
          title: "Show bookmarks panel"
          subtext: "Show the bookmarks panel beside the file view"
          subtextObjectName: "fileManagerSettingsSidebarSubtext"
          toggleObjectName: "fileManagerSettingsSidebarToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root._setSidebarOpen(checked)
        }

        SettingsToggleRow {
          objectName: "fileManagerSettingsPreviewRow"
          checkedValue: root.prefs.preview === true
          title: "Show preview panel"
          subtext: "Show the preview panel on the right"
          subtextObjectName: "fileManagerSettingsPreviewSubtext"
          toggleObjectName: "fileManagerSettingsPreviewToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root.controller.app.setPref("preview", checked)
        }

        SettingsToggleRow {
          objectName: "fileManagerSettingsTreeViewRow"
          checkedValue: root.prefs.tree === true
          title: "Tree view"
          subtext: "Show folders as an expandable tree in Details"
          subtextObjectName: "fileManagerSettingsTreeViewSubtext"
          toggleObjectName: "fileManagerSettingsTreeViewToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root.controller.app.setPref("tree", checked)
        }

        SettingsToggleRow {
          objectName: "fileManagerSettingsGitSignsRow"
          checkedValue: root.prefs.gitSigns === true
          title: "Show Git signs"
          subtext: "Show Git status signs"
          subtextObjectName: "fileManagerSettingsGitSignsSubtext"
          toggleObjectName: "fileManagerSettingsGitSignsToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root.controller.app.setPref("gitSigns", checked)
        }

        // The dropdown field and its shared list are the same primitives the
        // print and bulk-rename dialogs use; the list overlays the card.
        Rectangle {
          objectName: "fileManagerSettingsEmptyDoubleClickRow"
          width: parent.width
          height: 44
          radius: RoundingPolicy.radius
          color: "transparent"

          Column {
            anchors.left: parent.left
            anchors.leftMargin: Ui.s
            anchors.right: emptyDoubleClickField.left
            anchors.rightMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            spacing: 0

            Text {
              objectName: "fileManagerSettingsEmptyDoubleClickTitle"
              width: parent.width
              text: "Double-click on empty space"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }
            Text {
              objectName: "fileManagerSettingsEmptyDoubleClickSubtext"
              width: parent.width
              text: "Action for a double-click in the file view"
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              elide: Text.ElideRight
              textFormat: Text.PlainText
            }
          }

          DropdownField {
            id: emptyDoubleClickField
            objectName: "fileManagerSettingsEmptyDoubleClick"
            anchors.right: parent.right
            anchors.rightMargin: Ui.s
            anchors.verticalCenter: parent.verticalCenter
            width: 200
            compact: true
            value: root._emptyDoubleClickLabel(root.prefs.emptyDoubleClick)
            dropdown: emptyDoubleClickDropdown
          }
        }

        SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "BEHAVIOR" }

        SettingsToggleRow {
          objectName: "fileManagerSettingsExecutableWarningRow"
          checkedValue: root.prefs.executableWarning !== false
          title: "Warn before running executables"
          subtext: "Show the warning popup when an executable file is opened"
          subtextObjectName: "fileManagerSettingsExecutableWarningSubtext"
          toggleObjectName: "fileManagerSettingsExecutableWarningToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root.controller.app.setPref("executableWarning", checked)
        }

        SettingsToggleRow {
          objectName: "fileManagerSettingsRememberIconViewRow"
          checkedValue: root.prefs.rememberIconViewPerFolder === true
          title: "Remember icon view per folder"
          subtext: "Keep each folder's last Icons, List or Details view"
          subtextObjectName: "fileManagerSettingsRememberIconViewSubtext"
          toggleObjectName: "fileManagerSettingsRememberIconViewToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root.controller.app.setPref("rememberIconViewPerFolder", checked)
        }

        SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "THUMBNAILS" }

        SettingsThumbnailToggle {
          preference: "thumbnailImages"
          label: "Images"
          subtext: "Load image previews and cover art"
        }
        SettingsThumbnailToggle {
          preference: "thumbnailVideos"
          label: "Videos"
          subtext: "Load a still frame for each video"
        }
        SettingsThumbnailToggle {
          preference: "thumbnailAudio"
          label: "Audio"
          subtext: "Show embedded album art or a folder image"
        }

        // Local thumbnails share the kind switches above but not the
        // network budget: this limits decoder work, not a download.
        SettingsFieldRow {
          id: localMaxField
          objectName: "fileManagerLocalThumbnailSizeRow"
          title: "Maximum local file size"
          subtext: "0 means unlimited; the maximum finite size is 250 MiB."
          subtextObjectName: "fileManagerLocalThumbnailSizeSubtext"
          value: String(Math.round(Number(root.prefs.thumbnailLocalMaxBytes)
            / (1024 * 1024)))
          fieldObjectName: "fileManagerLocalThumbnailMax"
          // Fit the largest number and the MiB suffix together.
          longestValue: "250"
          fieldHeight: 26
          fontSize: Ui.fontS
          unit: "MiB"
          clearable: false
          fieldColor: Ui.solid("background_0")
          placeholder: "0"
          revertOnEscape: false
          wheelAdjustable: true
          input.horizontalAlignment: TextInput.AlignRight
          input.validator: IntValidator { bottom: 0; top: 999 }
          onEdited: (text) => { root._localMaxDirty = true }
          onCommitted: root._commitLocalMaxMiB()
          onStepped: (direction) => root._stepLocalMaxMiB(direction)
          onEscaped: {
            root._localMaxDirty = false
            root._focusView()
          }
        }

        // The warning tone is the shared Notice's yellow caution fill.
        Item {
          objectName: "fileManagerLocalThumbnailNotice"
          width: parent.width
          height: localNotice.height + Ui.m * 2

          Notice {
            id: localNotice
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Ui.s
            anchors.rightMargin: Ui.s
            tone: "warning"
            surfaceKey: "background_1"
            message: "Large local files take longer to decode and can use significant memory while a thumbnail is generated. Higher limits increase that cost."
          }
        }

        SettingsSubtitle { text: "BY VIEW" }

        SettingsThumbnailToggle {
          preference: "thumbnailIcons"
          lead: "Show thumbnails in"
          label: "View"
          tail: "view"
          subtext: "Thumbnails in the icon grid"
        }
        SettingsThumbnailToggle {
          preference: "thumbnailList"
          lead: "Show thumbnails in"
          label: "List"
          tail: "view"
          subtext: "Thumbnails in compact list rows"
        }
        SettingsThumbnailToggle {
          preference: "thumbnailDetails"
          lead: "Show thumbnails in"
          label: "Details"
          tail: "view"
          subtext: "Thumbnails in the detail rows"
        }

        SettingsSubtitle { text: "REMOTE" }

        SettingsThumbnailToggle {
          preference: "thumbnailRemote"
          lead: "Generate thumbnails on"
          label: "Remote devices"
          subtext: "Download previews from network locations"
        }

        SettingsFieldRow {
          id: remoteMaxField
          objectName: "fileManagerRemoteThumbnailSizeRow"
          title: "Maximum remote file size"
          subtext: "0 means unlimited; the maximum finite size is 100 MiB."
          subtextObjectName: "fileManagerRemoteThumbnailSizeSubtext"
          value: String(Math.round(Number(root.prefs.thumbnailRemoteMaxBytes)
            / (1024 * 1024)))
          fieldObjectName: "fileManagerRemoteThumbnailMax"
          // Fit the largest number and the MiB suffix together.
          longestValue: "100"
          fieldHeight: 26
          fontSize: Ui.fontS
          unit: "MiB"
          clearable: false
          fieldColor: Ui.solid("background_0")
          placeholder: "0"
          revertOnEscape: false
          wheelAdjustable: true
          opacity: root.prefs.thumbnailRemote === true ? 1 : 0.42
          actionable: root.prefs.thumbnailRemote === true
          input.horizontalAlignment: TextInput.AlignRight
          input.validator: IntValidator { bottom: 0; top: 999 }
          onEdited: (text) => { root._remoteMaxDirty = true }
          onCommitted: root._commitRemoteMaxMiB()
          onStepped: (direction) => root._stepRemoteMaxMiB(direction)
          onEscaped: {
            root._remoteMaxDirty = false
            root._focusView()
          }
        }

        // The shared MenuLib notice paints the warning chrome (tint,
        // border and shadow); the host owns only its outer spacing.
        Item {
          objectName: "fileManagerRemoteThumbnailNotice"
          width: parent.width
          height: remoteNotice.height + Ui.m * 2

          Notice {
            id: remoteNotice
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Ui.s
            anchors.rightMargin: Ui.s
            surfaceKey: "background_1"
            message: "Remote thumbnails are downloaded over the network. Enabling them increases bandwidth usage; the size limit bounds each download."
          }
        }


        SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "SIDEBAR" }

        SettingsThumbnailToggle {
          preference: "sidebarPlaces"
          lead: "Show"
          label: "Places"
          subtext: "Home, folders and Trash in the sidebar"
        }
        SettingsThumbnailToggle {
          preference: "sidebarBookmarks"
          lead: "Show"
          label: "Bookmarks"
          subtext: "Your pinned bookmark rows"
        }
        SettingsThumbnailToggle {
          preference: "sidebarNetworks"
          lead: "Show"
          label: "Networks"
          subtext: "Saved network locations"
        }
        SettingsThumbnailToggle {
          preference: "sidebarDisks"
          lead: "Show"
          label: "Disks"
          subtext: "Mounted and removable drives"
        }

        SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "WINDOWS" }

        SettingsToggleRow {
          objectName: "fileManagerSettingsTabsInsteadRow"
          checkedValue: root.prefs.openNewTabInstead === true
          title: "Open new tabs instead of windows"
          subtext: "For files opened from other apps"
          subtextObjectName: "fileManagerSettingsTabsInsteadSubtext"
          toggleObjectName: "fileManagerSettingsTabsInsteadToggle"
          animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
          onToggled: checked => root.controller.app.setPref("openNewTabInstead", checked)
        }

        SettingsSection { objectName: "fileManagerSettingsSectionHeader"; labelObjectName: "fileManagerSettingsSectionTitle"; ruleObjectName: "fileManagerSettingsSectionRule"; text: "STARTUP FOLDER" }
        Text {
          objectName: "fileManagerStartupDescription"
          width: parent.width
          text: "Choose where the app starts"
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
          wrapMode: Text.Wrap
          textFormat: Text.PlainText
        }

        Column {
          width: parent.width
          spacing: 0

          SettingsChoice {
            mode: "last"
            choiceLabel: "Last used folder"
            detail: "Return to the last folder opened in this session"
          }

          // The subordinate choice of the last-folder mode: without it a
          // session reopens at one folder, with it the whole strip comes
          // back. It stays in place so the option remains discoverable,
          // and goes inert while another startup mode is selected.
          Rectangle {
            objectName: "fileManagerRestoreTabsRow"
            x: Ui.s * 2 + 16
            width: Math.max(0, parent.width - x)
            height: 46
            radius: RoundingPolicy.radius
            color: "transparent"
            opacity: root.prefs.startupMode === "last" ? 1 : 0.42

            Column {
              anchors.left: parent.left
              anchors.right: restoreTabsToggle.left
              anchors.rightMargin: Ui.s
              anchors.verticalCenter: parent.verticalCenter
              spacing: 1

              Text {
                width: parent.width
                text: "Restore tabs"
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }
              Text {
                objectName: "fileManagerRestoreTabsSubtext"
                width: parent.width
                text: "Reopen every tab and the split view from the previous session"
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontXs
                elide: Text.ElideRight
                textFormat: Text.PlainText
              }
            }

            Toggle {
              id: restoreTabsToggle
              objectName: "fileManagerRestoreTabsToggle"
              anchors.right: parent.right
              anchors.rightMargin: Ui.s
              anchors.verticalCenter: parent.verticalCenter
              enabled: root.prefs.startupMode === "last"
              checked: root.prefs.restoreTabs === true
              animationsEnabled: MotionPolicy.enabled && settingsCard.reveal >= 0.999
              onToggled: (checked) => {
                root.controller.app.setPref("restoreTabs", checked)
                if (checked) Qt.callLater(root.persistSession)
              }
            }
          }

          SettingsChoice {
            mode: "home"
            choiceLabel: "Home folder"
            detail: String(Paths.home)
          }
          SettingsChoice {
            mode: "path"
            choiceLabel: "Predefined path"
            detail: "Always open the folder entered below"
          }

          Item {
            // Indented to the choice labels above: the field is the
            // Predefined path row's own control, not a peer of the three
            // modes. The extra height stays vertical breathing room around
            // the shared input token.
            height: 34
            width: parent.width

            InputField {
              id: startupPathField
              objectName: "fileManagerStartupPath"
              x: Ui.s * 2 + 16
              width: parent.width - x - startupFolderPick.width - Ui.s - Ui.s / 2
              height: parent.height
              enabled: root.prefs.startupMode === "path"
              opacity: enabled ? 1 : 0.42
              placeholder: "~/Documents or /home/you/Documents"
              leadingIcon: "file-folder"
              fontSize: Ui.fontS
              clearable: true
              value: root.settingsStartupPath
              onEdited: (text) => {
                root.settingsStartupPath = text
                root._commitStartupPath()
              }
              onAccepted: root._closeSettings()
              onEscaped: root._closeSettings()
            }

            IconButton {
              id: startupFolderPick
              objectName: "fileManagerStartupPathPick"
              x: startupPathField.x + startupPathField.width + Ui.s / 2
              anchors.verticalCenter: parent.verticalCenter
              enabled: root.prefs.startupMode === "path"
              name: "file-folder"
              // One square matching the field's height, not the bar slot.
              slotSize: parent.height
              iconSize: 16
              flat: true
              // Its own edge so it reads as a distinct control beside the
              // path field instead of a glyph floating on the row.
              borderKey: "foreground_1"
              tipText: "Choose folder"
              onClicked: root._pickStartupFolder()
            }

          }
        }
      }

      // Shared list for the empty-space double-click setting. It sits above
      // the settings card and anchors to the field that opened it.
      Dropdown {
        id: emptyDoubleClickDropdown
        objectName: "fileManagerSettingsEmptyDoubleClickMenu"
        anchors.fill: parent
        z: 92
        fitAnchor: true
        title: "Double-click on empty space"
        entries: root._emptyDoubleClickEntries()
        currentId: String(root.prefs.emptyDoubleClick ?? "selectAll")
        onActivated: entry => {
          root.controller.app.setPref("emptyDoubleClick",
            String(entry?.id ?? "selectAll"))
        }
      }

      // ------------------------------------------------------------ diagnostics
      Rectangle {
        id: diagnosticsScrim
        objectName: "fileManagerDiagnosticsScrim"
        visible: root.diagnosticsReveal > 0.001
        opacity: root.diagnosticsReveal
        anchors.fill: parent
        color: "#7A000000"
        z: 90
        MouseArea {
          anchors.fill: parent
          onClicked: root._closeDiagnostics()
          onWheel: (wheel) => wheel.accepted = true
        }
      }

      Rectangle {
        id: diagnosticsCard
        objectName: "fileManagerDiagnostics"
        visible: root.diagnosticsReveal > 0.001
        opacity: root.diagnosticsReveal
        scale: 0.97 + 0.03 * root.diagnosticsReveal
        transformOrigin: Item.Center
        transform: Translate { y: 8 * (1 - root.diagnosticsReveal) }
        anchors.centerIn: parent
        width: Math.max(340, Math.min(760, content.width - 80))
        height: Math.min(Math.max(320, diagnosticsWantedHeight),
          Math.max(240, content.height - Ui.l * 2))
        radius: RoundingPolicy.radius
        color: Ui.solid("background_1")
        border.width: 1
        border.color: Ui.tint("foreground_1", 0.18)
        z: 91

        readonly property real diagnosticsWantedHeight:
          diagnosticsHeader.height + diagnosticsSummary.implicitHeight
          + diagnosticsGroups.implicitHeight + diagnosticsFooter.height
          + Ui.l * 2 + Ui.m * 2

        MouseArea { anchors.fill: parent }

        Item {
          id: diagnosticsHeader
          anchors.top: parent.top
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.margins: Ui.l
          height: 28

          Title {
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            level: 1
            text: "Diagnostics"
            objectName: "fileManagerDiagnosticsTitle"
          }
        }

        Column {
          id: diagnosticsSummary
          objectName: "fileManagerDiagnosticsSummary"
          anchors.top: diagnosticsHeader.bottom
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: Ui.l
          anchors.rightMargin: Ui.l
          anchors.topMargin: Ui.m
          spacing: Ui.s

          Item {
            width: parent.width
            height: 20

            Row {
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s

              Rectangle {
                objectName: "fileManagerDiagnosticsSummaryDot"
                width: 8
                height: 8
                // The summary dot follows the compositor's rounding token; at
                // zero rounding it is a square, not a circle.
                radius: Math.min(width / 2, RoundingPolicy.radius)
                anchors.verticalCenter: parent.verticalCenter
                color: root._diagnosticSummaryColor(String(root.diagnosticsSummary.state ?? ""))
              }
              Text {
                objectName: "fileManagerDiagnosticsSummaryState"
                anchors.verticalCenter: parent.verticalCenter
                text: root._diagnosticSummaryLabel(String(root.diagnosticsSummary.state ?? ""))
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                font.bold: true
                textFormat: Text.PlainText
              }
            }

            Text {
              objectName: "fileManagerDiagnosticsCheckCount"
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              visible: !root.diagnosticsLoading
              text: Number(root.diagnosticsSummary.total ?? root.diagnosticsDaemons.length)
                + " checks"
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontS
              textFormat: Text.PlainText
            }

            Text {
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              visible: root.diagnosticsLoading
              text: "Checking…"
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              textFormat: Text.PlainText
            }
          }

          Row {
            objectName: "fileManagerDiagnosticsCounts"
            spacing: Ui.l
            Repeater {
              model: root._diagnosticCountRows()
              delegate: Text {
                required property var modelData
                text: modelData.count + " " + modelData.state
                color: root._diagnosticColor(String(modelData.state))
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                textFormat: Text.PlainText
              }
            }
          }

          Rectangle {
            objectName: "fileManagerDiagnosticsHealthBar"
            width: parent.width
            height: 6
            // The health bar follows the compositor's rounding token too; at
            // zero rounding it is a square-ended strip, at 3+ a pill.
            radius: Math.min(height / 2, RoundingPolicy.radius)
            color: Ui.tint("foreground_1", 0.12)
            clip: true

            readonly property real total: Number(root.diagnosticsSummary.total ?? 0)

            Row {
              anchors.fill: parent
              spacing: 0
              Repeater {
                id: healthSegments
                model: root._diagnosticSegments()
                delegate: Rectangle {
                  required property var modelData
                  required property int index
                  objectName: "fileManagerDiagnosticsHealthSegment"
                  readonly property real corner:
                    Math.min(height / 2, RoundingPolicy.radius)
                  width: parent.parent.total > 0
                    ? parent.parent.width * modelData.count / parent.parent.total : 0
                  height: parent.height
                  // Each segment owns its outer corners: the strip's rounded
                  // ends survive the child fill, and the seam stays square.
                  radius: 0
                  topLeftRadius: index === 0 ? corner : 0
                  bottomLeftRadius: index === 0 ? corner : 0
                  topRightRadius: index === healthSegments.count - 1 ? corner : 0
                  bottomRightRadius: index === healthSegments.count - 1 ? corner : 0
                  color: root._diagnosticColor(String(modelData.state))
                }
              }
            }
          }
        }

        Item {
          id: diagnosticsFooter
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          anchors.margins: Ui.l
          height: 40

          Button {
            objectName: "fileManagerDiagnosticsCopyReport"
            anchors.left: parent.left
            anchors.bottom: parent.bottom
            height: 28
            variant: "outline"
            animationsEnabled: MotionPolicy.enabled && root.diagnosticsReveal >= 0.999
            label: "Copy report"
            enabled: root.diagnosticsGroups.length > 0 && !root.diagnosticsLoading
            onClicked: root._copyDiagnosticsReport()
          }

          Row {
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            spacing: Ui.s

            Button {
              objectName: "fileManagerDiagnosticsRecheck"
              height: 28
              variant: "outline"
              animationsEnabled: MotionPolicy.enabled && root.diagnosticsReveal >= 0.999
              label: "Recheck"
              enabled: !root.diagnosticsLoading
              onClicked: root._recheckDiagnostics()
            }

            Button {
              objectName: "fileManagerDiagnosticsDone"
              height: 28
              variant: "primary"
              animationsEnabled: MotionPolicy.enabled && root.diagnosticsReveal >= 0.999
              label: "Done"
              onClicked: root._closeDiagnostics()
            }
          }
        }

        Item {
          id: diagnosticsViewport
          objectName: "fileManagerDiagnosticsViewport"
          anchors.top: diagnosticsSummary.bottom
          anchors.bottom: diagnosticsFooter.top
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: Ui.l
          anchors.rightMargin: Ui.l
          anchors.topMargin: Ui.m
          anchors.bottomMargin: Ui.m
          // Dedicated bar gutter. The list stops before the strip, so the
          // shared scrollbar never paints over a check, its message or its
          // background. Always reserved, so rows do not shift when it appears.
          readonly property int barGutter: 12

          Flickable {
            id: diagnosticsScroll
            objectName: "fileManagerDiagnosticsScroll"
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: parent.width - diagnosticsViewport.barGutter
            contentWidth: width
            contentHeight: diagnosticsGroups.implicitHeight
            boundsBehavior: Flickable.StopAtBounds
            flickableDirection: Flickable.VerticalFlick
            interactive: contentHeight > height
            clip: true

            Column {
              id: diagnosticsGroups
              width: diagnosticsScroll.width
              spacing: 0

            Text {
              visible: root.diagnosticsLoading && root.diagnosticsGroups.length === 0
              width: parent.width
              text: "Reading dependency status…"
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              textFormat: Text.PlainText
            }

            Text {
              visible: !root.diagnosticsLoading && root.diagnosticsGroups.length === 0
              width: parent.width
              text: "No diagnostics were reported."
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontXs
              textFormat: Text.PlainText
            }

            Repeater {
              model: root.diagnosticsGroups
              delegate: Column {
                required property var modelData
                width: diagnosticsGroups.width
                spacing: 0

                SettingsSection {
                  objectName: "fileManagerSettingsSectionHeader"
                  labelObjectName: "fileManagerSettingsSectionTitle"
                  ruleObjectName: "fileManagerSettingsSectionRule"
                  text: String(modelData.title ?? "")
                  air: Ui.l
                }

                Repeater {
                  // Nested JSON arrays reach QML as sequences, so this is a
                  // plain model assignment rather than an Array.isArray test.
                  model: modelData.checks ?? []
                  delegate: Column {
                    id: diagnosticCheck
                    required property var modelData
                    readonly property string checkId:
                      String(modelData.id ?? modelData.name ?? "")
                    readonly property string checkState: String(modelData.state ?? "")
                    readonly property string checkVersion: String(modelData.version ?? "")
                    readonly property string checkDescription: String(modelData.description ?? "")
                    readonly property string checkMessage: String(modelData.message ?? "")
                    readonly property string checkDetails: {
                      const rows = modelData.details
                      if (!rows || rows.length === undefined) return ""
                      const lines = []
                      for (let i = 0; i < rows.length; i++) lines.push(String(rows[i]))
                      return lines.join("\n")
                    }
                    readonly property string checkImpact: String(modelData.impact ?? "")
                    readonly property string checkResolution: String(modelData.resolution ?? "")

                    objectName: "fileManagerDiagnosticsCheck"
                    width: diagnosticsGroups.width
                    spacing: 3
                    bottomPadding: Ui.s

                    Item {
                      width: parent.width
                      height: Math.max(checkNameText.implicitHeight, statusLabel.implicitHeight)

                      Text {
                        id: checkNameText
                        anchors.left: parent.left
                        anchors.verticalCenter: parent.verticalCenter
                        text: diagnosticCheck.checkId
                        color: Ui.solid("foreground_0")
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontS
                        font.bold: true
                        textFormat: Text.PlainText
                      }

                      Text {
                        id: checkVersionText
                        anchors.left: checkNameText.right
                        anchors.leftMargin: Ui.s
                        anchors.verticalCenter: parent.verticalCenter
                        visible: diagnosticCheck.checkVersion !== ""
                        text: diagnosticCheck.checkVersion
                        color: Ui.tint("foreground_1", 0.5)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                        textFormat: Text.PlainText
                      }

                      Text {
                        anchors.left: checkVersionText.right
                        anchors.leftMargin: Ui.s
                        anchors.right: statusLabel.left
                        anchors.rightMargin: Ui.m
                        anchors.verticalCenter: parent.verticalCenter
                        visible: diagnosticCheck.checkDescription !== ""
                        text: diagnosticCheck.checkDescription
                        color: Ui.tint("foreground_1", 0.5)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontXs
                        elide: Text.ElideRight
                        textFormat: Text.PlainText
                      }

                      Text {
                        id: statusLabel
                        objectName: "fileManagerDiagnosticsStatus"
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        text: diagnosticCheck.checkState
                        color: root._diagnosticColor(diagnosticCheck.checkState)
                        font.family: Ui.fontFamily
                        font.pixelSize: Ui.fontS
                        font.bold: true
                        textFormat: Text.PlainText
                      }
                    }

                    Item {
                      objectName: "fileManagerDiagnosticsMessage"
                      x: Ui.m
                      width: parent.width - Ui.m
                      height: messageColumn.implicitHeight

                      Rectangle {
                        objectName: "fileManagerDiagnosticsAccent"
                        width: 2
                        height: parent.height
                        radius: 1
                        color: root._diagnosticColor(diagnosticCheck.checkState)
                      }

                      Column {
                        id: messageColumn
                        anchors.left: parent.left
                        anchors.leftMargin: Ui.s + 2
                        anchors.right: parent.right
                        spacing: 1

                        Text {
                          width: parent.width
                          visible: diagnosticCheck.checkMessage !== ""
                          text: diagnosticCheck.checkMessage
                          color: Ui.tint("foreground_0", 0.88)
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          wrapMode: Text.WordWrap
                          textFormat: Text.PlainText
                        }
                        Text {
                          width: parent.width
                          visible: diagnosticCheck.checkDetails !== ""
                          text: diagnosticCheck.checkDetails
                          color: Ui.tint("foreground_1", 0.55)
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          wrapMode: Text.WordWrap
                          textFormat: Text.PlainText
                        }
                        Text {
                          width: parent.width
                          visible: diagnosticCheck.checkImpact !== ""
                          text: "Impact: " + diagnosticCheck.checkImpact
                          color: Ui.tint("foreground_1", 0.8)
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontS
                          wrapMode: Text.WordWrap
                          textFormat: Text.PlainText
                        }
                        Text {
                          width: parent.width
                          visible: diagnosticCheck.checkResolution !== ""
                          text: "Resolution: " + diagnosticCheck.checkResolution
                          color: Ui.tint("foreground_1", 0.5)
                          font.family: Ui.fontFamily
                          font.pixelSize: Ui.fontXs
                          wrapMode: Text.WordWrap
                          textFormat: Text.PlainText
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }

          ScrollBar {
            objectName: "fileManagerDiagnosticsScrollBar"
            flickable: diagnosticsScroll
            restingOpacity: 0.35
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.right: parent.right
            anchors.rightMargin: 2
            thickness: 3
          }
        }
      }

      FileManagerArchiveDialog {
        id: archiveDialog
        anchors.fill: parent
        z: 92
        onOpenedChanged: if (opened) root._beginDialog("archive")
        formats: FileManagerBackend.archiveCapabilities?.formats ?? []
        lastFormat: root.controller.app.prefs.lastArchiveFormat
        formatLevels: root.controller.app.prefs.archiveLevels
        capsOn: root.capsOn
        onCheckFolder: (path, respond) => root._request("archiveAccess",
          { destination: path, replaceKey: "archive-folder-access" },
          () => respond(""), error => respond(error.message ?? "Could not check the destination folder."))
        onFormatChosen: formatId => root.controller.app.setPref("lastArchiveFormat", formatId)
        onLevelChosen: (formatId, level) => {
          const levels = Object.assign({}, root.controller.app.prefs.archiveLevels)
          levels[formatId] = level
          root.controller.app.setPref("archiveLevels", levels)
        }
        onSubmitted: (job, args) => {
          if (job.command === "archiveCompress") {
            root.controller.app.setPref("lastArchiveFormat", args.format)
            if (args.level !== undefined) {
              const levels = Object.assign({}, root.controller.app.prefs.archiveLevels)
              levels[args.format] = args.level
              root.controller.app.setPref("archiveLevels", levels)
            }
          }
          root._runArchive(job, args)
        }
        // Closing the card hands the keyboard back to the listing. The picker
        // and other shell surfaces own it while they are up, so the toplevel
        // is reactivated explicitly instead of trusting the compositor's
        // last-window restore.
        onClosed: {
          root._endDialog("archive")
          root._focusView()
          root.controller.app.controller?.focusWindow()
        }
        onActivationRequested: root.controller.app.controller?.focusWindow()
        onCapsToggleRequested: root.capsToggleRequested()
      }

      FileManagerShredDialog {
        id: shredDialog
        anchors.fill: parent
        z: 92
        onOpenedChanged: if (opened) root._beginDialog("shred")
        onSubmitted: (targets, options) => {
          root.controller.app.setPref("shredOptions", options)
          root._shredSelection(targets, options)
        }
        onClosed: {
          root._endDialog("shred")
          root._focusView()
          root.controller.app.controller?.focusWindow()
        }
        onActivationRequested: root.controller.app.controller?.focusWindow()
      }

      FileManagerMountPointDialog {
        id: mountPointDialog
        anchors.fill: parent
        z: 92
        onOpenedChanged: if (opened) root._beginDialog("mountPoint")
        onSubmitted: request => root._runMountPoint(request, true)
        onCancelRequested: root._cancelMountPoint()
        onClosed: {
          root._endDialog("mountPoint")
          if (root._activeDialog === "") root._focusView()
        }
      }

      FileManagerOpenWithPicker {
        id: openWithPicker
        anchors.fill: parent
        z: 93
        onOpenedChanged: if (opened) root._beginDialog("openWith")
        onInventoryRequested: (generation) => root._request("applications", {},
          result => openWithPicker.setApps(generation, result.apps),
          error => openWithPicker.setError(generation,
            String(error.message ?? "Could not list applications")))
        onLaunchRequested: (paths, appId, appName) =>
          root._launchOpenWith(paths, appId, appName)
        onClosed: {
          root._endDialog("openWith")
          root._focusView()
          root.controller.app.controller?.focusWindow()
        }
      }

      // Bulk Rename is compiled on its first use. Its preview work belongs to
      // the Files lane and starts only when the popup opens.
      Loader {
        id: bulkRenameLoader

        anchors.fill: parent
        z: 95
        active: false
        source: "FileManagerBulkRename.qml"

        onLoaded: {
          item.width = Qt.binding(function() { return bulkRenameLoader.width })
          item.height = Qt.binding(function() { return bulkRenameLoader.height })
        }
      }

      Connections {
        target: bulkRenameLoader.item

        function onCompleted(renamed, token, rootPath) {
          root._bulkRenameCompleted(renamed, token)
        }

        function onClosed() {
          root._endDialog("bulkRename")
          root._focusView()
          root.controller.app.controller?.focusWindow()
        }

        function onActivationRequested() {
          root.controller.app.controller?.focusWindow()
        }
      }

      // Print as... is not part of the window's startup tree. The loader
      // compiles the print surface the first time the action is chosen, so
      // neither its QML nor its CUPS reads cost anything before they are
      // needed.
      Loader {
        id: printDialogLoader

        anchors.fill: parent
        z: 94
        active: false
        source: "FileManagerPrintDialog.qml"

        onLoaded: {
          item.width = Qt.binding(function() { return printDialogLoader.width })
          item.height = Qt.binding(function() { return printDialogLoader.height })
        }
      }

      Connections {
        target: printDialogLoader.item

        function onPrintersRequested(requestId, paths) {
          root._request("printStatus", { paths: paths }, result => {
            root.printDialog?.setPrinters(requestId, result)
            // The dialog read is newer than the menu cache and covers the
            // same facts, so it becomes the cache too.
            FileManagerBackend.printStatus = result
            FileManagerBackend.printStatusAt = Date.now()
          }, error => root.printDialog?.setPrintersError(requestId,
            String(error.message ?? "Could not read the printers")))
        }

        function onCapabilitiesRequested(requestId, printer) {
          const stored = root.controller.app.prefs.printOptions?.[printer] ?? ({})
          const paths = root.printDialog?.targetPaths ?? []
          root._request("printCapabilities", {
            printer: printer, paths: paths, stored: stored
          }, result => root.printDialog?.setCapabilities(requestId, result),
          error => root.printDialog?.setCapabilitiesError(requestId,
            String(error.message ?? "Could not read this printer's capabilities")))
        }

        function onJobsRequested(requestId, printer) {
          root._request("printJobs", { printer: printer },
            result => root.printDialog?.setJobs(requestId, result),
            error => root.printDialog?.setJobsError(requestId,
              String(error.message ?? "Could not read the print queue")))
        }

        function onSubmitRequested(requestId, printer, options) {
          root._request("printSubmit", {
            printer: printer, paths: root.printDialog?.targetPaths ?? [],
            options: options
          }, result => root.printDialog?.setSubmitted(requestId, result),
          error => root.printDialog?.setSubmitError(requestId,
            String(error.message ?? "Could not send the print job")))
        }

        function onCancelJobRequested(requestId, printer, jobId) {
          root._request("printCancel", { printer: printer, job: jobId },
            result => root.printDialog?.setCancelled(requestId, printer, jobId, ""),
            error => root.printDialog?.setCancelled(requestId, printer, jobId,
              String(error.message ?? "Could not cancel the print job")))
        }

        function onPreferenceChanged(printer, values) {
          root._rememberPrintOptions(printer, values)
        }

        function onSubmitted(printer, documents) {
          root._showNotice("Sent " + documents
            + (documents === 1 ? " document to " : " documents to ") + printer)
          root._refreshPrintStatus()
        }

        function onClosed() {
          root._endDialog("print")
          root._focusView()
          root.controller.app.controller?.focusWindow()
        }
      }

      ToolTip {
        objectName: "fileManagerTreeEmptyTooltip"
        anchorItem: root._treeEmptyTipAnchor
        text: "This folder is empty"
        open: root._treeEmptyTipOpen && root._treeEmptyTipAnchor !== null
        side: "top"
        maxWidth: 180
        delay: 0
      }

      // ------------------------------------------------------------- context menu
      MouseArea {
        visible: contextMenu.open
        anchors.fill: parent
        z: 88
        // This click belongs to the menu, not to the listing underneath. The
        // flag keeps the next press from becoming a double-click on the view.
        onClicked: {
          root._dismissClickPending = true
          root._closeMenus()
        }
        onWheel: (wheel) => wheel.accepted = true
      }

      ContextMenu {
        id: contextMenu
        entries: root._menuEntries
        boundWidth: content.width
        boundHeight: content.height
        z: 89
        onActivated: (entry) => root._menuActivated(entry)
        onClosed: root.menuOpen = false
      }
    }

  // -------------------------------------------------------------- sort menu
  function _sortCascadeEntries(pane) {
    const targetPane = pane === "split" ? "split" : "main"
    const key = targetPane === "split" ? root.splitSortKey : root.prefs.sortKey
    const descending = targetPane === "split"
      ? root.splitSortDescending : root.prefs.sortDescending === true
    return [
      { label: "Name", indicator: "radio", checked: key === "name", payload: "sort:name" },
      { label: "Size", indicator: "radio", checked: key === "size", payload: "sort:size" },
      { label: "Modified", indicator: "radio", checked: key === "modified", payload: "sort:modified" },
      { label: "Type", indicator: "radio", checked: key === "type", payload: "sort:type" },
      { label: "Git", indicator: "radio", checked: key === "git", payload: "sort:git" },
      { label: "Created", indicator: "radio", checked: key === "created", payload: "sort:created" },
      { separator: true },
      { label: "Ascending", indicator: "radio", checked: !descending, payload: "direction:asc" },
      { label: "Descending", indicator: "radio", checked: descending, payload: "direction:desc" },
      { separator: true },
      { label: "Hidden files last", indicator: "check", checked: root.prefs.hiddenLast === true, payload: "hiddenLast" },
      { label: "Folders first", indicator: "check", checked: root.prefs.foldersFirst !== false, payload: "foldersFirst" },
      { label: "Tree view", indicator: "check", checked: root.prefs.tree === true, payload: "tree" }
    ]
  }

  function _groupCascadeEntries(pane) {
    const targetPane = pane === "split" ? "split" : "main"
    const key = targetPane === "split" ? root.splitGroupKey : root.mainGroupKey
    return [
      { label: "Don't group", indicator: "radio", checked: key === "none", payload: "group:none" },
      { separator: true },
      { label: "Name", indicator: "radio", checked: key === "name", payload: "group:name" },
      { label: "Type", indicator: "radio", checked: key === "type", payload: "group:type" },
      { label: "Size", indicator: "radio", checked: key === "size", payload: "group:size" },
      { label: "Date modified", indicator: "radio", checked: key === "modified", payload: "group:modified" },
      { label: "Date created", indicator: "radio", checked: key === "created", payload: "group:created" }
    ]
  }

  function _openSortMenu(pane) {
    const targetPane = pane === "split" || (pane === undefined && root.splitFocused)
      ? "split" : "main"
    root._menuTarget = { kind: "sort", pane: targetPane }
    root._menuEntries = root._sortCascadeEntries(targetPane).concat([
      { separator: true },
      { label: "Group by", icon: "group", cascade: root._groupCascadeEntries(targetPane) }
    ])
    root.menuOpen = true
    contextMenu.openFor(sortButton.mapToItem(content, 0, 0, sortButton.width, sortButton.height))
  }

  // The context menu is declared inside `content`, but the sort menu is opened
  // from a function on the holder. Relay the activation through the one menu
  // handler by recognising the sort payloads there.
  function _sortMenuActivated(entry) {
    const payload = String(entry?.payload ?? "")
    const pane = root._menuTarget?.pane === "split" ? "split" : "main"
    if (payload.startsWith("sort:")) {
      root._setSort(payload.substring(5), pane)
      return
    }
    if (payload.startsWith("group:")) {
      root._setGroup(payload.substring(6), pane)
      return
    }
    if (payload === "hiddenLast") {
      root.controller.app.setPref("hiddenLast", root.prefs.hiddenLast !== true)
      root._rebuild()
      root._rebuildSplit()
      return
    }
    if (payload === "foldersFirst") {
      root.controller.app.setPref("foldersFirst", root.prefs.foldersFirst === false)
      root._rebuild()
      root._rebuildSplit()
      return
    }
    if (payload === "tree") {
      root.controller.app.setPref("tree", root.prefs.tree !== true)
      root._handleTreePrefChange()
      root._rebuild()
      root._rebuildSplit()
      return
    }
    if (payload === "direction" || payload === "direction:asc"
        || payload === "direction:desc") {
      const next = payload === "direction:desc" ? true
        : payload === "direction:asc" ? false
        : (pane === "split" ? root.splitSortDescending !== true
          : root.prefs.sortDescending !== true)
      root.controller.app.setPref(pane === "split"
        ? "splitSortDescending" : "sortDescending", next)
      if (pane === "split") root._rebuildSplit()
      else root._rebuild()
    }
  }
}
