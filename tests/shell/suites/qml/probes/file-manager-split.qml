// Probe: split view motion and state, draggable column order, the paste
// conflict prompt and the native drive properties popup. The shell test suite
// creates VB_FM_SPLIT_DIR with one file in dest/ and the same name in src/.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.features.pickers.filePicker
import qs.common

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string fixture: String(Quickshell.env("VB_FM_SPLIT_DIR") ?? "")
  property var fm: null
  property int phase: 0
  property int settleWait: 0
  property int retries: 0
  property bool sawMidOpen: false
  property bool sawMidClose: false
  property bool sawMainResizeMid: false
  property string originalOrder: ""
  property string keepPath: ""

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function findNamed(node, name) {
    if (!node) return null
    if (node.objectName === name) return node
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findNamed(kids[i], name)
      if (hit) return hit
    }
    return null
  }

  function findAllNamed(node, name, found) {
    found = found || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) probe.findAllNamed(kids[i], name, found)
    return found
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.visible = true
      probe.fm._navigate(probe.fixture + "/dest", false)
      probe.kv("constructed", probe.fm !== null)
    } catch (e) {
      probe.kv("probe.error", "construct: " + e)
      console.log("##DONE##")
      return
    }
    stateTimer.start()
  }

  Timer {
    id: stateTimer
    interval: 110
    repeat: true
    running: false

    onTriggered: {
      const fm = probe.fm
      try {
        if (!fm) return
        if (probe.phase === 0) {
          if (fm.rows.length === 0 || !FilePicker.bookmarksReady) return
          const bookmarkSection = probe.findNamed(fm.window.contentItem, "fileManagerBookmarks")
          if (bookmarkSection && Math.abs(bookmarkSection.height - 97) > 0.02
              && probe.retries++ < 30) return
          probe.retries = 0
          probe.kv("bookmarkRows", fm.bookmarkedRows.length)
          probe.kv("bookmarkOverlapsPlace", fm.bookmarkedRows.some(row =>
            String(row.path) === String(Paths.home)))
          probe.kv("bookmarkRendered", probe.findNamed(fm.window.contentItem,
            "fileManagerBookmarkRow") !== null)
          probe.kv("bookmarkPanelHeight", bookmarkSection ? bookmarkSection.height : -1)
          const firstBookmark = fm.bookmarkedRows[0]
          fm._openBookmarkEditor(firstBookmark)
          const editor = probe.findNamed(fm.window.contentItem, "fileManagerBookmarkDialog")
          const editorPath = probe.findNamed(fm.window.contentItem, "fileManagerBookmarkPath")
          const editorName = probe.findNamed(fm.window.contentItem, "fileManagerBookmarkName")
          probe.kv("bookmarkEditorOpens", editor !== null && fm.bookmarkEditOpen === true
            && editorPath !== null && editorPath.text === firstBookmark.path
            && editorName !== null && editorName.text === "")
          fm.bookmarkEditPath = probe.fixture + "/src"
          fm.bookmarkEditLabel = ""
          fm._submitBookmarkEditor()
          const editedBookmark = fm.bookmarkedRows[0]
          probe.kv("bookmarkEditorSaves", editedBookmark !== undefined
            && editedBookmark.path === probe.fixture + "/src"
            && editedBookmark.label === "src")
          probe.kv("bookmarkEditorCloses", fm.bookmarkEditOpen === false
            && fm.bookmarkEditError === "")
          fm._openBookmarkEditor(fm.bookmarkedRows[0])
          fm.bookmarkEditLabel = "Pinned"
          fm._submitBookmarkEditor()
          const renamedBookmark = fm.bookmarkedRows[0]
          probe.kv("bookmarkEditorRenames", renamedBookmark !== undefined
            && renamedBookmark.path === probe.fixture + "/src"
            && renamedBookmark.label === "Pinned")
          const bookmarkColumn = probe.findNamed(fm.window.contentItem,
            "fileManagerBookmarkColumn")
          const bookmarksBefore = fm.bookmarkedRows.map(row => row.path).join("|")
          if (bookmarkColumn !== null && bookmarkColumn.rows.length === 2) {
            // Public drag contract (scene Y): press at row 0's centre, then
            // move one slot. The insertion line is the column's shared
            // reorderInsertionLine, looked up inside this column because
            // every reorderable section carries the same probe name.
            const pressSceneY = bookmarkColumn.mapToItem(null, 0,
              bookmarkColumn.rowHeight / 2).y
            bookmarkColumn.beginDrag(0, pressSceneY)
            bookmarkColumn.updateDrag(pressSceneY + bookmarkColumn.unit)
            const reorderLine = probe.findNamed(bookmarkColumn,
              "reorderInsertionLine")
            probe.kv("bookmarkReorderLine", reorderLine !== null
              && reorderLine.visible && reorderLine.height === 2)
            bookmarkColumn.endDrag()
            const bookmarksAfter = fm.bookmarkedRows.map(row => row.path).join("|")
            const rows = bookmarksBefore.split("|")
            probe.kv("bookmarkReorder", bookmarksAfter !== bookmarksBefore
              && bookmarksAfter === [rows[1], rows[0]].join("|"))
          } else {
            probe.kv("bookmarkReorderLine", false)
            probe.kv("bookmarkReorder", false)
          }
          probe.originalOrder = (fm.prefs.columnOrder || []).join(",")
          fm._toggleSplitView()
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          probe.sawMidOpen = fm.splitReveal > 0.01 && fm.splitReveal < 0.99
          const listing = probe.findNamed(fm.window.contentItem, "fileManagerListing")
          probe.sawMainResizeMid = listing !== null && listing.width > 361 && listing.width < 722
          for (const prefix of ["fileManagerTab", "fileManagerSplitTab"]) {
            const strip = probe.findNamed(fm.window.contentItem, prefix + "s")
            const add = probe.findNamed(fm.window.contentItem, prefix + "Add")
            const chip = probe.findNamed(fm.window.contentItem, prefix + "Chip")
            probe.kv(prefix + "TracksWidth", probe.sawMidOpen && strip && add && chip
              && Math.abs(chip.width - (strip.width - add.width)) < 1)
          }
          probe.kv("externalFileOffer", fm._externalFileUris(["/tmp/a #.txt", "/tmp/b% c"])
            === "file:///tmp/a%20%23.txt\r\nfile:///tmp/b%25%20c\r\n")
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          const pane = probe.findNamed(fm.window.contentItem, "fileManagerSplit")
          const resizer = probe.findNamed(fm.window.contentItem, "fileManagerSplitResizer")
          const header = probe.findNamed(fm.window.contentItem, "fileManagerSplitHeader")
          const listing = probe.findNamed(fm.window.contentItem, "fileManagerListing")
          probe.kv("splitOpenMid", probe.sawMidOpen)
          probe.kv("splitOpenState", fm.prefs.splitOpen === true)
          probe.kv("splitPaneFound", pane !== null)
          probe.kv("splitResizerFound", resizer !== null)
          probe.kv("splitHeaderHidden", header === null || header.visible === false)
          probe.kv("splitPaneWidth", pane ? pane.width : -1)
          probe.kv("splitPanePosition", pane ? pane.x : -1)
          probe.kv("splitMainWidth", listing ? listing.width : -1)
          probe.kv("splitMainResizedMid", probe.sawMainResizeMid)
          probe.kv("splitPathEnd", fm.splitDir.substring(fm.splitDir.length - 5))
          probe.kv("splitRows", fm.splitRows.length)
          const splitRowsBefore = fm.splitRows.length
          const mainRowsBefore = fm.rows.length
          fm._focusPane("split")
          fm._toggleHidden()
          probe.kv("splitHiddenPerPanel", fm.splitShowHidden
            && fm.prefs.showHidden !== true
            && fm.splitRows.length === splitRowsBefore + 1
            && fm.rows.length === mainRowsBefore)
          fm._toggleHidden()
          probe.kv("splitHiddenRestored", fm.splitShowHidden !== true
            && fm.splitRows.length === splitRowsBefore)
          fm._focusPane("split")
          const mainPath = probe.findNamed(fm.window.contentItem, "fileManagerPathBar")
          const splitPath = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitPathBar")
          probe.kv("splitPathFieldsFound", mainPath !== null && splitPath !== null
            && splitPath.visible)
          fm._openPathEditor("split")
          probe.kv("splitPathEditorPane", fm.pathEditing && fm.pathPane === "split"
            && fm.pathDraft === fm.splitDir)
          fm._closePathEditor()
          fm._focusPane("split")
          fm._keyPressed({ key: Qt.Key_L, modifiers: Qt.ControlModifier,
            accepted: false })
          probe.kv("ctrlLEditsFocusedPane", fm.pathEditing
            && fm.pathPane === "split" && fm.pathDraft === fm.splitDir)
          fm._closePathEditor()
          const mainMenuRow = fm.rows.length > 0 ? fm.rows[0] : null
          if (mainMenuRow) fm._openRowMenu(mainMenuRow, { x: 320, y: 320 })
          const mainLabels = fm._menuEntries.filter(item => !item.separator)
            .map(item => item.label)
          probe.kv("mainContextRightActions", mainLabels.join("|"))
          probe.kv("mainContextHasRight", mainLabels.includes("Copy to Right Pane")
            && mainLabels.includes("Move to Right Pane"))
          fm._closeMenus()
          const splitClose = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitTabClose")
          probe.kv("splitTabCloseFound", splitClose !== null)
          fm._focusPane("split")
          fm._toggleSearch()
          const splitSearchField = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitSearchField")
          const mainSearchField = probe.findNamed(fm.window.contentItem,
            "fileManagerSearchField")
          probe.kv("splitSearchFocusedPane", fm.splitSearchOpen && !fm.searchOpen)
          probe.kv("splitSearchFieldInPath", splitSearchField !== null
            && splitSearchField.visible && splitSearchField.parent === splitPath)
          probe.kv("mainSearchFieldHidden", mainSearchField !== null
            && !mainSearchField.visible)
          probe.kv("pathsVisibleInSearch", mainPath !== null && mainPath.visible
            && splitPath !== null && splitPath.visible)
          probe.kv("mainRowsUntouchedBySplitSearch", fm.rows.length === 1)
          fm.splitSearchQuery = "same"
          fm._runSearch("split")
          probe.retries = 0
          probe.phase = 19
          return
        }
        if (probe.phase === 19) {
          if (fm.splitSearching && probe.retries++ < 40) return
          probe.retries = 0
          probe.kv("splitSearchResults", fm.splitSearchOpen
            && fm.splitRows.length === 1 && fm.splitRows[0].name === "same.txt")
          probe.kv("splitSearchQueryIsPerPane", fm.splitSearchQuery === "same"
            && fm.searchQuery === "")
          fm._closeSplitSearch(false)
          probe.kv("splitSearchClosed", !fm.splitSearchOpen
            && fm.splitSearchQuery === "" && fm.splitRows.length === 1)
          probe.retries = 0
          probe.phase = 190
          return
        }
        if (probe.phase === 190) {
          // Geometry is read here, seconds after the pane opened, so the two
          // panes' widths have settled. They are compared to each other and
          // to the pane, never to a fixed pixel value: the layout contract is
          // equal halves and adjacency, not a particular window size.
          const geomPane = probe.findNamed(fm.window.contentItem, "fileManagerSplit")
          const geomListing = probe.findNamed(fm.window.contentItem, "fileManagerListing")
          const geomStrip = probe.findNamed(fm.window.contentItem, "fileManagerSplitTabs")
          probe.kv("splitPanesEqualWidth", geomPane !== null && geomListing !== null
            && geomPane.width > 0 && Math.abs(geomPane.width - geomListing.width) <= 1)
          probe.kv("splitPaneAdjacent", geomPane !== null && geomListing !== null
            && Math.abs(geomPane.x - (geomListing.x + geomListing.width)) <= 1)
          probe.kv("splitTabStripFitsPane", geomStrip !== null && geomPane !== null
            && geomStrip.width <= geomPane.width + 0.5
            && geomStrip.width + 2 * Ui.s >= geomPane.width - 1)
          // The field fades and slides out on the shared reveal; the field is
          // gone only once that progress has landed.
          if (fm.splitSearchReveal > 0.001 && probe.retries++ < 80) return
          probe.retries = 0
          probe.kv("searchFieldRestored", probe.findNamed(fm.window.contentItem,
            "fileManagerSplitSearchField").visible === false)
          FileManagerApp.setPref("view", "details")
          FileManagerApp.setPref("splitView", "details")
          FileManagerApp.setPref("zoom", 0)
          FileManagerApp.setPref("splitZoom", 3)
          probe.phase = 20
          return
        }
        if (probe.phase === 20) {
          const pane = probe.findNamed(fm.window.contentItem, "fileManagerSplit")
          const header = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitDetailsHeader")
          // The header slides open with the view crossfade, so wait for its
          // reveal to settle before comparing it to the zoomed row height.
          if (header === null || !header.visible
              || Math.abs(header.height - fm.splitRowHeight) >= 0.5) return
          const separator = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitSeparator")
          probe.kv("splitDetailsHeader", header !== null && header.visible)
          probe.kv("splitHeaderHeight", header ? header.height : -1)
          probe.kv("splitZoomRowHeight", fm.splitRowHeight)
          probe.kv("splitHeaderFollowsZoom", header !== null
            && Math.abs(header.height - fm.splitRowHeight) < 0.5)
          probe.kv("splitPaneBorder", pane ? pane.border.width : -1)
          probe.kv("splitSeparatorFound", separator !== null)
          const tabs = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitTabs")
          const mainTabs = probe.findNamed(fm.window.contentItem,
            "fileManagerTabs")
          probe.kv("splitTabStripFound", tabs !== null && tabs.visible)
          probe.kv("mainTabStripShownInSplit", mainTabs !== null && mainTabs.visible)
          probe.kv("splitTabStripWidth", tabs ? tabs.width : -1)
          probe.kv("splitTabStripInsidePane", tabs !== null && pane !== null
            && Math.abs(tabs.width - pane.width) < 1)
          probe.kv("splitTabStripAligned", tabs !== null && mainTabs !== null
            && Math.abs(tabs.mapToItem(fm.window.contentItem, 0, 0).y
              - mainTabs.mapToItem(fm.window.contentItem, 0, 0).y) < 1)
          probe.kv("splitTabCount", fm.splitTabs.length)
          probe.kv("splitTabActive", fm.activeSplitTabId !== "")
          const splitFocus = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitTabFocus")
          const mainFocus = probe.findNamed(fm.window.contentItem,
            "fileManagerTabFocus")
          probe.kv("splitFocusMarked", splitFocus !== null
            && splitFocus.opacity > 0.9)
          probe.kv("mainFocusUnmarked", mainFocus !== null
            && mainFocus.opacity < 0.1)
          const rubber = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitRubberBand")
          const splitGrid = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitGrid")
          const splitList = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitList")
          probe.kv("splitRubberBandPresent", rubber !== null)
          probe.kv("splitWheelNotTouch", splitGrid !== null && splitList !== null
            && splitGrid.interactive === false && splitList.interactive === false)
          probe.kv("splitIncrementalModel", splitList !== null
            && splitList.model === fm.splitViewModel
            && fm.splitViewModel.count === fm.splitRows.length)
          const mainList = probe.findNamed(fm.window.contentItem, "fileManagerList")
          const mainItem = mainList ? mainList.itemAtIndex(0) : null
          const splitItem = splitList ? splitList.itemAtIndex(0) : null
          probe.kv("mainRowHeightMatches", mainItem !== null
            && Math.abs(mainItem.height - fm.rowHeight) < 0.5)
          probe.kv("splitRowHeightMatches", splitItem !== null
            && Math.abs(splitItem.height - fm.splitRowHeight) < 0.5)
          const firstRow = fm.splitRows[0]
          fm._openSplitRowMenu(firstRow, { x: 640, y: 320 })
          const rowLabels = fm._menuEntries.filter(item => !item.separator)
            .map(item => item.label)
          probe.kv("splitContextMenu", fm.menuOpen
            && fm._menuTarget?.pane === "split")
          probe.kv("splitContextActions", rowLabels.join("|"))
          probe.kv("splitContextHasMove", rowLabels.includes("Move to Left Pane"))
          const selectAllEntry = fm._menuEntries.find(item =>
            item.payload === "splitSelectAll")
          if (selectAllEntry) fm._menuActivated(selectAllEntry)
          probe.kv("splitMenuDispatches", selectAllEntry !== undefined
            && fm.splitSelectedPaths.length === fm.splitRows.length
            && fm.splitRows.length > 0)
          probe.kv("dragMultiSelection", fm._dragPathsForPane("split", 0).length
            === fm.splitRows.length)
          fm._closeMenus()
          const splitPaneItem = probe.findNamed(fm.window.contentItem,
            "fileManagerSplit")
          if (splitPaneItem) {
            const splitPoint = splitPaneItem.mapToItem(fm.window.contentItem,
              splitPaneItem.width / 2, splitPaneItem.height / 2)
            fm._dragSourcePane = "main"
            probe.kv("dragReverseTargetDetected",
              fm._dragDropPaneAt(splitPoint.x, splitPoint.y) === "split")
            fm._dragActive = true
            fm._dragPaths = [probe.fixture + "/dest/same.txt"]
            fm._updateDragDropTarget(splitPoint.x, splitPoint.y)
            const splitHighlight = probe.findNamed(fm.window.contentItem,
              "fileManagerSplitDropHighlight")
            const mainTabsItem = probe.findNamed(fm.window.contentItem,
              "fileManagerTabs")
            probe.kv("dragMainToSplitTarget", fm._dragDropPane === "split")
            probe.kv("dragMainToSplitOverlay", splitHighlight !== null
              && splitHighlight.visible && splitHighlight.radius === 0
              && splitHighlight.height > 0 && splitHighlight.y
                >= (mainTabsItem ? mainTabsItem.height : 0))
            fm._dragActive = true
            fm._dragPaths = [probe.fixture + "/src/same.txt"]
            const mainListingItem = probe.findNamed(fm.window.contentItem,
              "fileManagerListing")
            const mainPoint = mainListingItem.mapToItem(fm.window.contentItem,
              mainListingItem.width / 2, mainListingItem.height / 2)
            fm._dragSourcePane = "split"
            fm._updateDragDropTarget(mainPoint.x, mainPoint.y)
            const mainHighlight = probe.findNamed(fm.window.contentItem,
              "fileManagerMainDropHighlight")
            probe.kv("dragSplitToMainTarget", fm._dragDropPane === "main")
            probe.kv("dragSplitToMainOverlay", mainHighlight !== null
              && mainHighlight.visible && mainHighlight.radius === 0
              && mainHighlight.height > 0)
            fm._dragSourcePane = ""
            fm._dragDropPane = ""
          } else {
            probe.kv("dragReverseTargetDetected", false)
          }
          fm._openSplitEmptyMenu({ x: 640, y: 320 })
          const emptyLabels = fm._menuEntries.filter(item => !item.separator)
            .map(item => item.label)
          probe.kv("splitEmptyContextMenu", fm.menuOpen
            && fm._menuTarget?.kind === "splitEmpty")
          probe.kv("splitEmptyActions", emptyLabels.join("|"))
          fm._closeMenus()
          const mainTabCount = fm.tabs.length
          fm._openInNewTab(probe.fixture + "/src", true)
          probe.kv("splitTabAddedCount", fm.splitTabs.length)
          probe.kv("splitTabRoutesRight", fm.splitTabs.length === 2
            && fm.tabs.length === mainTabCount)
          probe.kv("splitTabActivates", fm.activePane === "split")
          const splitTabsItem = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitTabs")
          const splitAdd = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitTabAdd")
          const closedTabId = fm.splitTabs[0].id
          if (splitTabsItem && splitAdd && fm.splitTabs.length === 2) {
            const tabWidth = (splitTabsItem.width - splitAdd.width) / 2
            const chipPoint = splitTabsItem.mapToItem(fm.window.contentItem,
              tabWidth / 2, splitTabsItem.height / 2)
            fm._dragSourcePane = "main"
            fm._dragActive = true
            const hit = fm._dragTabAt(chipPoint.x, chipPoint.y)
            probe.kv("dragTabHit", hit !== null && hit.pane === "split"
              && hit.id === closedTabId)
            fm._updateDragDropTarget(chipPoint.x, chipPoint.y)
            probe.kv("dragTabTargeted", fm._dragTabId === closedTabId
              && fm._dragDropPane === "split")
            probe.kv("dragTabTimer", fm.dragTabTimer.interval === 300
              && fm.dragTabTimer.running)
            fm._openDragTab()
            probe.kv("dragTabAutoOpened", fm.activeSplitTabId === closedTabId
              && fm.splitDir.endsWith("/dest"))
            if (fm.splitTabs.length > 1) fm._activateSplitTab(fm.splitTabs[1].id)
            fm._clearDragTab()
            fm._dragActive = false
            fm._dragSourcePane = ""
            fm._dragDropPane = ""
          } else {
            probe.kv("dragTabHit", false)
            probe.kv("dragTabTargeted", false)
            probe.kv("dragTabTimer", false)
            probe.kv("dragTabAutoOpened", false)
          }
          fm._dragActive = true
          fm._dragPaths = [probe.fixture + "/src/drag-copy.txt"]
          fm._dragName = "drag-copy.txt"
          fm._dragIcon = "file"
          fm._dragDropPane = "split"
          fm._dragContentX = 500
          fm._dragContentY = 300
          const overlay = probe.findNamed(fm.window.contentItem,
            "fileManagerDragOverlay")
          const overlayIcon = probe.findNamed(fm.window.contentItem,
            "fileManagerDragOverlayIcon")
          const overlayName = probe.findNamed(fm.window.contentItem,
            "fileManagerDragOverlayName")
          probe.kv("dragOverlayFound", overlay !== null && overlay.visible)
          probe.kv("dragOverlayIdentity", overlayIcon !== null
            && overlayIcon.name === "file" && overlayName !== null
            && overlayName.text === "drag-copy.txt")
          fm._dragActive = false
          fm._dragPaths = []
          fm._dragDropPane = ""
          FileManagerApp.setPref("splitZoom", 0)
          FileManagerApp.setPref("splitView", "icons")
          probe.phase = 21
          return
        }
        if (probe.phase === 21) {
          probe.kv("splitTabPath", fm.splitDir.substring(fm.splitDir.length - 3))
          probe.kv("splitTabTitle", fm._tabTitle(fm.splitTabs[1]))
          const rubber = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitRubberBand")
          const grid = probe.findNamed(fm.window.contentItem, "fileManagerSplitGrid")
          const item = grid ? grid.itemAtIndex(0) : null
          if (item && rubber) {
            const start = item.mapToItem(rubber, 3, 3)
            const end = item.mapToItem(rubber, item.width - 3, item.height - 3)
            fm._clearSplitSelection()
            fm._splitRubberBegin(start.x, start.y)
            fm._splitRubberMove(end.x, end.y)
            fm._splitRubberEnd()
          }
          // The rubber band's selection lands through bindings that settle on
          // the next frame; a loaded runner can miss the first one. Wait for
          // the state (bounded) instead of sampling a fixed tick.
          const statusModule = probe.findNamed(fm.window.contentItem,
            "fileManagerStatusSelection")
          const previewName = probe.findNamed(fm.window.contentItem,
            "fileManagerPreviewName")
          if (fm.splitSelectedPaths.length !== 1
              || fm.focusSelectedPaths.length !== 1) {
            if (++probe.settleWait <= 30) return
          }
          probe.kv("splitRubberSelected", fm.splitSelectedPaths.length === 1)
          probe.kv("splitStatusReacts", statusModule !== null
            && statusModule.visible && fm.focusSelectedPaths.length === 1)
          probe.kv("splitPreviewReacts", previewName !== null
            && previewName.text === String(fm.focusSelectedRow?.name ?? ""))
          probe.settleWait = 0
          fm._focusPane("main")
          probe.phase = 24
          return
        }
        if (probe.phase === 24) {
          const splitFocus = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitTabFocus")
          const mainFocus = probe.findNamed(fm.window.contentItem,
            "fileManagerTabFocus")
          if (mainFocus !== null && mainFocus.opacity <= 0.9) {
            if (++probe.settleWait <= 30) return
          }
          probe.kv("mainFocusMarkedAfterClick", mainFocus !== null
            && mainFocus.opacity > 0.9)
          probe.kv("splitFocusUnmarkedAfterClick", splitFocus !== null
            && splitFocus.opacity < 0.1)
          probe.settleWait = 0
          fm._focusPane("split")
          probe.phase = 25
          return
        }
        if (probe.phase === 25) {
          const splitFocus = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitTabFocus")
          if (splitFocus !== null && splitFocus.opacity <= 0.9) {
            if (++probe.settleWait <= 30) return
          }
          probe.settleWait = 0
          probe.kv("splitFocusRestored", splitFocus !== null
            && splitFocus.opacity > 0.9)
          fm._openLocation(probe.fixture + "/src", true)
          probe.kv("sidebarOpensFocusedPane", fm.activePane === "split"
            && fm.splitDir.endsWith("/src"))
          fm._loadSplitDir(probe.fixture + "/dest", true)
          probe.phase = 22
          return
        }
        if (probe.phase === 22) {
          probe.kv("splitNavBackReady", fm._splitBack.length > 0)
          probe.kv("splitFocusedForNav", fm.activePane === "split")
          probe.kv("mainDirBeforeSplitNav",
            fm.dir.substring(fm.dir.length - 4))
          fm._goBack()
          probe.phase = 23
          return
        }
        if (probe.phase === 23) {
          probe.kv("splitNavBack", fm.splitDir.substring(fm.splitDir.length - 3))
          probe.kv("mainDirAfterSplitNav",
            fm.dir.substring(fm.dir.length - 4))
          probe.kv("splitFocusedAfterNav", fm.activePane === "split")
          probe.kv("splitBackHistory", fm._splitBack.length)
          probe.kv("splitForwardHistory", fm._splitForward.length > 0)
          fm._closeSplitTab(fm.splitTabs[0].id)
          probe.kv("splitTabClosed", fm.splitTabs.length === 1)
          probe.kv("splitTabCloseKeptPane", fm.splitOpen
            && fm.splitDir.endsWith("/src"))
          const dragRow = fm.splitRows.find(row => row.name === "drag-copy.txt")
          const mainListing = probe.findNamed(fm.window.contentItem,
            "fileManagerListing")
          let targetPoint = null
          if (mainListing) {
            targetPoint = mainListing.mapToItem(fm.window.contentItem,
              mainListing.width / 2, mainListing.height / 2)
          }
          if (dragRow && targetPoint) {
            fm._selectSplitIndex(fm.splitRows.indexOf(dragRow), 0, true)
            fm._dragSourcePane = "split"
            probe.kv("dragTargetDetected",
              fm._dragDropPaneAt(targetPoint.x, targetPoint.y) === "main")
            fm._dragActive = true
            fm._dragPaths = [String(dragRow.path)]
            fm._dragDropPane = "main"
            fm._dragCopyMode = true
            fm._dropOnOtherPane(Qt.ControlModifier)
          } else {
            probe.kv("dragTargetDetected", false)
          }
          probe.retries = 0
          probe.phase = 27
          return
        }
        if (probe.phase === 27) {
          // Wait for the transfer lane to go idle, then give the reply a beat.
          if (fm.operationBusy || probe.retries++ < 2) return
          const dest = probe.fixture + "/dest/drag-copy.txt"
          const startMove = (copied) => {
            probe.kv("dragCopyStarted", true)
            probe.kv("dragCopyLanded", true)
            probe.kv("dragCopyWasCopy", copied)
            const moveRow = fm.splitRows.find(row => row.name === "drag-move.txt")
            const mainListing = probe.findNamed(fm.window.contentItem,
              "fileManagerListing")
            if (moveRow && mainListing) {
              fm._selectSplitIndex(fm.splitRows.indexOf(moveRow), 0, true)
              fm._dragSourcePane = "split"
              fm._dragPaths = [String(moveRow.path)]
              fm._dragDropPane = "main"
              fm._dragCopyMode = false
              fm._dragActive = true
              fm._dropOnOtherPane(0)
              probe.retries = 0
              probe.phase = 28
              return
            }
            probe.kv("dragMoveStarted", false)
            probe.phase = 3
          }
          FileManagerBackend.request("stat", { path: dest }, result => {
            if (result.isDir !== false) {
              probe.kv("dragCopyStarted", false)
              probe.kv("dragCopyLanded", false)
              probe.kv("dragCopyWasCopy", false)
              probe.kv("dragMoveStarted", false)
              probe.phase = 3
              return
            }
            // A copy leaves its source behind; that is what separates it from
            // the move tested next. A silent transfer has no live task left to
            // name its kind, so the filesystem is the authority.
            const source = probe.fixture + "/src/drag-copy.txt"
            FileManagerBackend.request("stat", { path: source },
              () => startMove(true),
              () => startMove(false))
          }, error => {
            probe.kv("dragCopyStarted", false)
            probe.kv("dragCopyLanded", false)
            probe.kv("dragCopyWasCopy", false)
            probe.kv("dragMoveStarted", false)
            probe.phase = 3
          })
          return
        }
        if (probe.phase === 28) {
          if (fm.operationBusy || probe.retries++ < 2) return
          const movedTo = probe.fixture + "/dest/drag-move.txt"
          FileManagerBackend.request("stat", { path: movedTo }, result => {
            const landed = result.isDir === false
            probe.kv("dragMoveStarted", landed)
            const source = probe.fixture + "/src/drag-move.txt"
            FileManagerBackend.request("stat", { path: source }, function() {
              probe.kv("dragMoveWasMove", false)
              probe.kv("dragMoveLanded", false)
              probe.phase = 29
            }, error => {
              probe.kv("dragMoveWasMove", landed)
              probe.kv("dragMoveLanded", landed)
              probe.phase = 29
            })
          }, function() {
            probe.kv("dragMoveStarted", false)
            probe.kv("dragMoveWasMove", false)
            probe.kv("dragMoveLanded", false)
            probe.phase = 3
          })
          return
        }
        if (probe.phase === 29) {
          fm._dragSourcePane = "split"
          fm._dragPaths = [probe.fixture + "/src/same.txt"]
          fm._dragDropPane = "main"
          fm._dragCopyMode = false
          fm._dragActive = true
          fm._dropOnOtherPane(0)
          probe.retries = 0
          probe.phase = 30
          return
        }
        if (probe.phase === 30) {
          if (fm.prompt.kind !== "fileConflict" && probe.retries++ < 25) return
          probe.kv("dragConflictPrompt", fm.prompt.kind === "fileConflict")
          probe.kv("dragConflictTitle", fm.prompt.title)
          fm._closePrompt()
          fm._dragActive = false
          fm._dragPaths = []
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          // The two fields are created while the split is still opening. Their
          // widths are a layout result, so read them after a further tick
          // rather than in the same turn the split was focused: on a loaded
          // host the second field can still be one layout pass behind.
          const evenMain = probe.findNamed(fm.window.contentItem, "fileManagerPathBar")
          const evenSplit = probe.findNamed(fm.window.contentItem,
            "fileManagerSplitPathBar")
          probe.kv("splitPathFieldsEven", evenMain !== null && evenSplit !== null
            && Math.abs(evenMain.width - evenSplit.width) < 1)
          const grid = probe.findNamed(fm.window.contentItem, "fileManagerSplitGrid")
          const mainList = probe.findNamed(fm.window.contentItem, "fileManagerList")
          probe.kv("splitIndependentIcons", grid !== null && grid.visible
            && mainList !== null && mainList.visible && fm.prefs.view === "details")
          FileManagerApp.setPref("view", "details")
          FileManagerApp.setPref("splitView", "details")
          fm._toggleSplitView()
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          probe.sawMidClose = fm.splitReveal > 0.01 && fm.splitReveal < 0.99
          probe.kv("splitCloseMid", probe.sawMidClose)
          probe.phase = 5
          return
        }
        if (probe.phase === 5) {
          probe.kv("splitClosed", fm.prefs.splitOpen === false && fm.splitReveal === 0)
          fm._openInSplit(probe.fixture + "/src")
          probe.phase = 6
          return
        }
        if (probe.phase === 6) {
          const entries = fm._emptyMenuEntries()
          const openIn = entries.find(item => item.payload === "openIn")
          const entry = openIn?.cascade?.find(item => item.label === "Open in Split View")
          const splitRootAt = entries.findIndex(item => item.payload === "rootBrowse")
          probe.kv("splitRootAfterOpenIn",
            entries.indexOf(openIn) >= 0 && splitRootAt === entries.indexOf(openIn) + 1)
          probe.kv("splitReopened", fm.prefs.splitOpen === true)
          probe.kv("splitPathReopened", fm.splitDir.substring(fm.splitDir.length - 3))
          probe.kv("splitMenuDisabled", entry !== undefined && entry.enabled === false)
          fm._reorderDetailColumn("size", 900)
          probe.kv("columnOrderChanged",
            (fm.prefs.columnOrder || []).join(",") !== probe.originalOrder)
          fm.clipboardPaths = [probe.fixture + "/src/same.txt"]
          fm.dir = probe.fixture + "/dest"
          fm.activePane = "main"
          fm._reload()
          fm._paste()
          probe.retries = 0
          probe.phase = 7
          return
        }
        if (probe.phase === 7) {
          if (fm.prompt.kind !== "fileConflict" && probe.retries++ < 25) return
          const field = probe.findNamed(fm.window.contentItem, "fileManagerPromptField")
          probe.kv("pastePromptKind", fm.prompt.kind)
          probe.kv("pastePromptTitle", fm.prompt.title)
          probe.kv("pastePromptValue", fm.promptValue)
          probe.kv("pastePromptIcon", fm.prompt.icon)
          probe.kv("pastePromptAccept", fm.prompt.accept)
          probe.kv("pastePromptOverwrite", fm.prompt.allowOverwrite)
          probe.kv("pasteSelectStart", field && field.input ? field.input.selectionStart : -1)
          probe.kv("pasteSelectEnd", field && field.input ? field.input.selectionEnd : -1)
          fm._closePrompt()
          // Pasting the file into its own folder is the same-path case: the
          // prompt must keep the filename, hide Overwrite, and offer only a
          // renamed copy.
          fm.clipboardPaths = [probe.fixture + "/dest/same.txt"]
          fm.dir = probe.fixture + "/dest"
          fm.activePane = "main"
          fm._paste()
          probe.retries = 0
          probe.phase = 8
          return
        }
        if (probe.phase === 8) {
          if (fm.prompt.kind !== "fileConflict" && probe.retries++ < 25) return
          const field = probe.findNamed(fm.window.contentItem, "fileManagerPromptField")
          probe.kv("samePromptKind", fm.prompt.kind)
          probe.kv("samePromptTitle", fm.prompt.title)
          probe.kv("samePromptValue", fm.promptValue)
          probe.kv("samePromptOverwrite", fm.prompt.allowOverwrite)
          probe.kv("sameSelectStart", field && field.input ? field.input.selectionStart : -1)
          probe.kv("sameSelectEnd", field && field.input ? field.input.selectionEnd : -1)
          fm._closePrompt()
          if (fm.devices.length === 0) {
            probe.kv("devicePromptKind", "no-device")
            console.log("##DONE##")
            stateTimer.stop()
            return
          }
          fm._showDeviceProperties(fm.devices[0])
          probe.retries = 0
          probe.phase = 9
          return
        }
        if (probe.phase === 9) {
          if (fm.prompt.kind !== "deviceProperties" && probe.retries++ < 25) return
          const details = probe.findNamed(fm.window.contentItem, "fileManagerPromptLines")
          probe.kv("devicePromptKind", fm.prompt.kind)
          probe.kv("devicePromptTitle", fm.prompt.title)
          probe.kv("devicePromptLines", (fm.prompt.lines || []).length)
          probe.kv("devicePromptColumns", details ? details.columns : -1)
          const card = details && details.parent ? details.parent.parent : null
          probe.kv("devicePromptWidth", card ? Math.round(card.width) : -1)
          fm._closePrompt()
          // A same-folder refresh is not navigation: the selected row and any
          // open search belong to the user, not to the reload.
          fm._focusPane("split")
          if (fm.splitRows.length > 0) fm._selectSplitIndex(0, 0, true)
          probe.keepPath = fm.splitSelectedPath
          fm._loadSplitDir(fm.splitDir, false)
          probe.retries = 0
          probe.phase = 10
          return
        }
        if (probe.phase === 10) {
          if (fm.splitLoading && probe.retries++ < 25) return
          probe.kv("splitSelectionKeptOnRefresh", probe.keepPath !== ""
            && fm.splitSelectedPath === probe.keepPath
            && fm.splitSelectedPaths.length === 1)
          let closers = 0
          while (fm.splitTabs.length > 0 && closers++ < 8)
            fm._closeSplitTab(fm.splitTabs[0].id)
          probe.kv("splitLastTabForgotten", fm.splitTabs.length === 0
            && fm.splitDir === "" && fm.prefs.splitOpen === false)
          fm._toggleSplitView()
          probe.kv("splitReopensBesideMain", fm.prefs.splitOpen === true
            && fm.splitTabs.length === 1 && fm.splitDir === fm.dir)
          // Closing the last left tab hands the window to the right pane
          // instead of ending the session. One split tab remains here, so it
          // must become the only main tab with its folder and view intact.
          const splitDir = fm.splitDir
          const splitView = fm.prefs.splitView
          while (fm.tabs.length > 1) fm._closeTab(fm.tabs[fm.tabs.length - 1].id)
          fm._closeTab(fm.tabs[0].id)
          probe.kv("lastMainTabPromotesSplit", fm.tabs.length === 1
            && fm.activePane === "main" && fm.prefs.splitOpen === false
            && fm.splitTabs.length === 0 && fm.dir === splitDir
            && fm.prefs.view === splitView)
          console.log("##DONE##")
          stateTimer.stop()
        }
      } catch (e) {
        probe.kv("probe.error", "phase " + probe.phase + ": " + e)
        console.log("##DONE##")
        stateTimer.stop()
      }
    }
  }
}
