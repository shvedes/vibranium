// Probe: the File Manager window's tab state, strip reveal, progress toast and
// close guard. The window is constructed offscreen with no directory load, so
// this reads the real QML graph without touching the user's files. Rotation
// itself is pinned structurally by the contract suite: RotationAnimator is
// render-thread driven and does not advance under the offscreen platform.
import QtQuick
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1180
  height: 760

  property var fm: null
  property var tabStrip: null
  property var toast: null
  property var samples: []
  property var sidebarCloseSamples: []
  property var sidebarOpenSamples: []
  property var previewCloseSamples: []
  property real gridScrollY: 0
  property string acceptColorStart: ""
  property int originalSizeWidth: 84
  property var originalColumns: ({})
  property var originalColumnVisible: ({})
  property string originalView: "details"
  property string originalSortKey: "name"
  property bool originalSortDescending: false
  property bool originalFoldersFirst: true
  property int tick: 0
  property int phase: 0

  property var operationKey: null

  function beginOperation(label, kind, cancellable) {
    if (probe.operationKey !== null) FileManagerBackend._finishOperation(probe.operationKey, null)
    probe.operationKey = FileManagerBackend._addOperation("probe", {
      slot: "files", label: label, kind: kind, cancellable: cancellable, hideCounts: kind === "delete"
    })
  }

  function progress(values) {
    FileManagerBackend._updateOperation(probe.operationKey, {
      progress: Object.assign({ notice: true }, values)
    })
  }

  function progressQuiet(values) {
    FileManagerBackend._updateOperation(probe.operationKey, {
      progress: Object.assign({ notice: false }, values)
    })
  }

  function finishOperation(label, failed, summary) {
    FileManagerBackend._finishOperation(probe.operationKey, {
      label: label, failed: failed, summaryText: summary
    })
    probe.operationKey = null
  }

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function findNamed(node, name) {
    if (!node) return null
    if (node.objectName === name) return node
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = findNamed(kids[i], name)
      if (hit) return hit
    }
    return null
  }

  // Notifications now stack, so several cards can carry the same objectName
  // and the one under test is always the newest - the last in tree order.
  function findLastNamed(node, name) {
    const found = probe.findAllNamed(node, name)
    return found.length > 0 ? found[found.length - 1] : null
  }

  // Viewport bands that no delegate covers. A blank grid scrolls to a band
  // instead of drawing its cells there, even though the cells still exist.
  function viewportGaps(view) {
    const spans = []
    const items = view.contentItem.children
    for (let i = 0; i < items.length; i++) {
      const item = items[i]
      if (item.height <= 0) continue
      const top = item.y - view.contentY
      const bottom = top + item.height
      if (bottom <= 0 || top >= view.height) continue
      spans.push([Math.max(0, top), Math.min(view.height, bottom)])
    }
    spans.sort((a, b) => a[0] - b[0])
    const bands = []
    let cursor = 0
    for (let i = 0; i < spans.length; i++) {
      if (spans[i][0] > cursor + 1)
        bands.push(Math.round(cursor) + "-" + Math.round(spans[i][0]))
      cursor = Math.max(cursor, spans[i][1])
    }
    if (cursor < view.height - 1)
      bands.push(Math.round(cursor) + "-" + Math.round(view.height))
    return bands.join(",")
  }

  function findAllNamed(node, name, out) {
    const found = out || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) findAllNamed(kids[i], name, found)
    return found
  }

  function fail(where, e) {
    probe.kv("probe.error", where + ": " + (e && e.message ? e.message : e))
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    // The probe asserts real reveal frames, so it cannot depend on the host's
    // Hyprland animation setting. The live suites use the same test-only gate.
    MotionPolicy.debugForceOn = true
    try {
      probe.fm = fmComp.createObject(probe, {})
      const bootContent = probe.fm.window?.contentItem
      const bootSidebar = probe.findNamed(bootContent, "fileManagerSidebar")
      const bootPreview = probe.findNamed(bootContent, "fileManagerPreview")
      probe.kv("paneWidthsAtBoot", bootSidebar !== null && bootPreview !== null
        && Math.round(bootSidebar.width) === Math.round(FileManagerApp.prefs.sidebarWidth)
        && Math.round(bootPreview.width) === Math.round(FileManagerApp.prefs.previewWidth))
      probe.kv("bootWidths", [bootSidebar ? bootSidebar.width : -1,
        bootPreview ? bootPreview.width : -1,
        FileManagerApp.prefs.sidebarWidth, FileManagerApp.prefs.previewWidth]);
      probe.kv("bootLayout", [probe.fm.compactLayout, probe.fm.window.width,
        probe.fm.window.contentItem ? probe.fm.window.contentItem.width : -1])
      probe.kv("paneMotionDeferredAtBoot", probe.fm._paneMotionReady === false)
      probe.originalView = probe.fm.prefs.view
      // The suite exercises detail columns, row rename and the horizontal
      // table: pin the view instead of inheriting the host's last choice.
      FileManagerApp.setPref("view", "details")
      FileManagerApp.setPref("sidebarOpen", true)
      FileManagerApp.setPref("preview", true)
      probe.fm.window.visible = true
      probe.kv("constructed", probe.fm !== null)
      probe.kv("window", probe.fm !== null && probe.fm.window !== null)
      probe.tabStrip = probe.findNamed(probe.fm.window?.contentItem, "fileManagerTabs")
      probe.kv("tabStripFound", probe.tabStrip !== null)
      probe.kv("tabsShown", probe.fm.tabsShown)
      probe.kv("stripHeightInitial", probe.tabStrip ? probe.tabStrip.height : -1)

    } catch (e) {
      probe.fail("construct", e)
      console.log("##DONE##")
      return
    }
    probe.phase = 1
    stateTimer.start()
  }

  Timer {
    id: stateTimer
    interval: 30
    repeat: true
    running: false

    onTriggered: {
      try {
        if (probe.phase === 1) {
          const fm = probe.fm
          // One implicit tab; an unfocused tab keeps the active one; a focused
          // tab takes over; closing it returns to the remaining tab.
          fm.dir = Paths.home
          fm.tabs = []
          fm.activeTabId = ""
          fm._syncTabLocation()
          const first = fm.activeTabId
          probe.kv("initialTabs", fm.tabs.length)
          fm._newTab(Paths.home, false)
          probe.kv("unfocusedTabAdded", fm.tabs.length === 2 && fm.activeTabId === first)
          fm._newTab(Paths.home, true)
          const focused = fm.activeTabId
          probe.kv("focusedTabActive", fm.tabs.length === 3 && focused !== first)
          probe.kv("focusedTabId", focused !== "")
          fm._closeTab(focused)
          probe.kv("closedTab", fm.tabs.length === 2 && fm.activeTabId !== "")
          probe.kv("tabTitles", fm.tabs.map(t => fm._tabTitle(t)).join("|"))
          fm._activateTabNumber(1)
          const numberedFirst = fm.activeTabId === fm.tabs[0].id
          fm._activateTabNumber(2)
          probe.kv("tabNumberSwitch", numberedFirst
            && fm.activeTabId === fm.tabs[1].id)

          // A warm tab must repaint the rows it left with, not sort the folder
          // again. This is the click-to-paint path behind tab switching.
          const tabHome = fm.activeTabId
          fm.dir = "/tmp/tab-cache"
          fm.loading = false
          fm.loadError = ""
          fm.baseEntries = [
            { name: "a.txt", path: "/tmp/tab-cache/a.txt", isDir: false,
              size: 1, modified: 1, hidden: false, kind: "text" },
            { name: "b.txt", path: "/tmp/tab-cache/b.txt", isDir: false,
              size: 1, modified: 1, hidden: false, kind: "text" },
            { name: "c.txt", path: "/tmp/tab-cache/c.txt", isDir: false,
              size: 1, modified: 1, hidden: false, kind: "text" }
          ]
          fm._rebuild()
          fm._syncTabLocation()
          fm._captureActiveTab()
          const homeTab = fm.tabs.find(tab => tab.id === tabHome)
          const paintedRows = fm.rows
          const cachedTab = { id: "tab-cache-check", dir: "/tmp/tab-cache",
            trashOpen: false, back: [], forward: [], selectedPath: "",
            selectedPaths: [], anchorIndex: -1, anchorPath: "",
            listing: homeTab.listing }
          fm.tabs = fm.tabs.concat([cachedTab])
          fm.activeTabId = cachedTab.id
          fm.rows = []
          fm._applyTab(cachedTab)
          probe.kv("tabCacheRestoresRows", fm.rows === paintedRows
            && fm.rows.length === 3)
          fm.tabs = fm.tabs.filter(tab => tab.id !== cachedTab.id)
          fm.activeTabId = tabHome

          fm.tabsShown = false
          probe.phase = 2
          probe.tick = 0
          return
        }
        if (probe.phase === 2) {
          probe.tick++
          if (probe.tick === 2) {
            probe.samples = []
            probe.fm.tabsShown = true
          }
          if (probe.tick >= 2 && probe.tick <= 12)
            probe.samples.push(Math.round(probe.tabStrip.height * 10) / 10)
          if (probe.tick === 12) {
            probe.kv("stripHeightFrames", probe.samples.join(","))
            probe.kv("stripFinalHeight", probe.tabStrip.height)
            probe.kv("stripSlid", probe.samples[0] < probe.samples[probe.samples.length - 1])
            probe.kv("stripIntermediate", probe.samples.some(v => v > 0 && v < probe.tabStrip.height))
            const content = probe.fm.window?.contentItem
            const listing = probe.findNamed(content, "fileManagerListing")
            const sidebar = probe.findNamed(content, "fileManagerSidebar")
            probe.kv("tabStripMatchesView", listing !== null
              && Math.abs(probe.tabStrip.width - listing.width) < 1)
            probe.kv("tabStripStartsAtSidebar", sidebar !== null
              && Math.abs(probe.tabStrip.x - sidebar.width) < 1)
            probe.kv("tabStripGeometry", [probe.tabStrip.x,
              sidebar ? sidebar.width : -1, probe.fm.compactLayout])
            const chips = probe.findAllNamed(content, "fileManagerTabChip")
            probe.kv("tabChipCount", chips.length)
            probe.kv("tabChipsEqual", chips.length === 2
              && Math.abs(chips[0].width - chips[1].width) < 1)
            probe.kv("tabChipsFill", chips.length === 2
              && chips[0].width > probe.tabStrip.width * 0.4)
            const tabClose = probe.findNamed(content, "fileManagerTabClose")
            const tabTitle = probe.findNamed(content, "fileManagerTabTitle")
            probe.kv("tabCloseScaled", tabClose !== null
              && tabClose.slotSize >= 24 && tabClose.iconSize >= 12)
            probe.kv("tabTitleLarger", tabTitle !== null
              && tabTitle.font.pixelSize > 11)
            const addTab = probe.findNamed(content, "fileManagerTabAdd")
            probe.kv("newTabSquare", addTab !== null
              && Math.abs(addTab.width - addTab.height) < 0.5)
            probe.kv("newTabFullHeight", addTab !== null
              && Math.abs(addTab.height - probe.tabStrip.height) < 0.5)

            const fm = probe.fm
            const branchTabs = fm.tabs.length
            const placeRows = probe.findAllNamed(content, "fileManagerPlaceRow")
            if (placeRows.length > 0) placeRows[0].middleClicked()
            probe.kv("placeMiddleClickTab", fm.tabs.length === branchTabs + 1)
            fm.tabs = fm.tabs.slice(0, branchTabs)
            fm.activeTabId = fm.tabs[0].id
            probe.beginOperation("Copying 2 items", "copy", true)
            probe.progressQuiet({ done: 4, total: 100, bytesPerSecond: 1048576,
              filesDone: 1, filesTotal: 10, foldersDone: 0, foldersTotal: 5 })
            probe.phase = 3
            probe.tick = 0
            return
          }
          return
        }
        if (probe.phase === 3) {
          probe.tick++
          const fm = probe.fm
          if (probe.tick === 1) {
            // The first progress frame is internal: no card exists until the
            // backend marks a later frame eligible.
            probe.kv("silentOperationNoCard",
              probe.findLastNamed(fm.window?.contentItem, "fileManagerToast") === null)
            probe.progress({ done: 40, total: 100, bytesPerSecond: 1048576,
              filesDone: 3, filesTotal: 10, foldersDone: 1, foldersTotal: 5 })
          }
          if (probe.tick === 3) {
            const content = fm.window?.contentItem
            probe.toast = probe.findLastNamed(content, "fileManagerToast")
            const bar = probe.findLastNamed(content, "fileManagerToastProgress")
            const spinner = probe.findLastNamed(content, "fileManagerToastSpinner")
            const cancel = probe.findLastNamed(content, "fileManagerToastCancel")
            const stats = probe.findLastNamed(content, "fileManagerToastStats")
            probe.kv("toastFound", probe.toast !== null)
            probe.kv("toastVisible", probe.toast !== null && probe.toast.visible)
            probe.kv("toastWidth", probe.toast ? probe.toast.width : -1)
            probe.kv("toastMinWidth", probe.toast !== null
              && probe.toast.minWidth === 390
              && probe.toast.width >= Math.min(probe.toast.maxWidth, 390) - 0.5)
            probe.kv("toastDynamicWidth", probe.toast !== null
              && Math.abs(probe.toast.width - Math.min(probe.toast.maxWidth,
                Math.max(probe.toast.minWidth,
                  probe.toast.contentWidth + 2 * Ui.outerPad))) < 0.5)
            probe.kv("toastBarHeight", bar ? bar.height : -1)
            probe.kv("toastBarValue", bar ? bar.value : -1)

            probe.kv("toastSpinnerFound", spinner !== null)
            probe.kv("toastSpinnerVisible", spinner !== null && spinner.visible)
            probe.kv("toastSpinnerRunning", spinner !== null && spinner.running === true)
            const spinnerY = spinner ? spinner.mapToItem(probe.toast, 0, 0).y : -1
            const barY = bar ? bar.mapToItem(probe.toast, 0, 0).y : -1
            probe.kv("toastSpinnerAbove", spinner !== null && bar !== null
              && spinnerY < barY)
            probe.kv("toastBarFullWidth", bar !== null
              && Math.abs(bar.width - bar.parent.width) < 1)
            probe.kv("toastCancelVisible", cancel !== null && cancel.visible)
            probe.kv("toastCancelXmark", cancel !== null && cancel.name === "xmark")
            probe.kv("toastStats", fm.toastStats)
            probe.kv("toastStatsRich", stats ? stats.text : "")
            probe.kv("toastPercent", fm.toastPercent)
            probe.kv("activeNoticeNoDwell", fm.notices.every(entry =>
              entry.settled === true || entry.dwellMs === 0))
          }
          if (probe.tick === 13) {
            fm._requestClose()
            probe.kv("closePromptOpen", fm.closePrompt !== null)
            probe.kv("closePromptKind", fm.closePrompt?.kind)
            probe.kv("closePromptAccept", fm.closePrompt?.accept)
            fm._dismissPrompt()

            probe.finishOperation("Copying 2 items", false,
              "2 items copied  ·  1.0 GB  ·  4.2 s")
            const summary = probe.findLastNamed(fm.window?.contentItem, "fileManagerToastSummary")
            probe.kv("toastSummary", summary ? summary.text : "")
            probe.kv("toastSummaryVisible", summary !== null && summary.visible)
            // A settled card reports no progress: the bar must be gone, not
            // parked at full under the summary.
            const settledBar = probe.findLastNamed(fm.window?.contentItem, "fileManagerToastProgress")
            probe.kv("toastBarHiddenOnSettle", settledBar !== null && settledBar.visible === false)

            probe.beginOperation("Deleting 1 item", "delete", false)
            fm._requestClose()
            probe.kv("closePromptUncancellable",
              fm.closePrompt?.kind === "closeBusy" && fm.closePrompt?.accept === "Keep working")
            fm._dismissPrompt()
            probe.finishOperation("Deleted 1 item", false, "1 file • 0.0 s")
            probe.beginOperation("Deleting 1 item", "delete", true)
            probe.finishOperation("Permission denied", true, "1 folder • 0.0 s")
            probe.kv("failedSummaryHidden", fm.operationSummary === "")

            // Notifications stack: the finished operation keeps its own card
            // and the notice is a second one, newest at the bottom of the pile.
            probe.beginOperation("Copying 1 file", "copy", false)
            probe.progress({ done: 1, total: 2, filesDone: 1, filesTotal: 2 })
            probe.finishOperation("Copied 1 file", false, "1 file copied")
            fm._showNotice("Error mounting /dev/sdb", true)
            const stackContent = fm.window?.contentItem
            const cards = probe.findAllNamed(stackContent, "fileManagerToast")
            const newestCard = cards.length > 0 ? cards[cards.length - 1] : null
            const olderCard = cards.length > 1 ? cards[cards.length - 2] : null
            probe.kv("noticeStackSeparate", newestCard !== null && olderCard !== null
              && newestCard !== olderCard
              && newestCard.task === null && newestCard.message === "Error mounting /dev/sdb"
              && olderCard.task !== null && olderCard.task.label === "Copied 1 file")
            probe.kv("noticeStackNewestBelow", newestCard !== null && olderCard !== null
              && newestCard.parent !== null && olderCard.parent !== null
              && newestCard.parent.y > olderCard.parent.y)
            // The card may still be fading in when the notice arrives, so the
            // test is that its entry still owns the finished operation and its
            // summary, not that the fade has already finished.
            probe.kv("noticeStackKeepsContent", olderCard !== null
              && olderCard.entry !== null && olderCard.task !== null
              && olderCard.summary.indexOf("file copied") >= 0)
            probe.kv("operationDwellContentAware",
              fm._noticeDwellForTask({ label: "Copied 2 files",
                summaryText: "2 files copied to /home/user/Documents/Projects/Vibranium" })
              > fm._noticeDwellForTask({ label: "Copied" }))
            probe.kv("operationDwellErrorLonger",
              fm._noticeDwellForTask({ label: "Permission denied", failed: true })
              > fm._noticeDwellForTask({ label: "Permission denied" }))
            probe.kv("operationDwellPromptPersistent",
              fm._noticeDwellForTask({ label: "Replace?", conflict: {} }) === 0)

            // Delete already names its count in the label; the stats line stays empty.
            probe.beginOperation("Deleting 1 item", "delete", true)
            probe.progress({ filesTotal: 1, filesDone: 1 })
            probe.kv("deleteStatsHidden", fm.toastStats === "")
            probe.finishOperation("Deleted 1 item", false, "1 file • 0.0 s")
            probe.kv("deleteSummaryCountHidden", fm.operationSummary === "0.0 s")

            // Counts are accented only in the rendered notice text.
            probe.beginOperation("Copying 2 files", "copy", false)
            probe.progress({ filesTotal: 2, filesDone: 1 })
            probe.kv("toastStatsAccented", fm.toastStatsRich.indexOf("<font") >= 0)
            probe.finishOperation("Copied 2 files", false, "2 files copied • 1.0 s")
            probe.kv("toastSummaryAccented", fm.operationSummaryRich.indexOf("<font") >= 0)
            probe.phase = 4
            probe.tick = 0
            return
          }
          return
        }
        if (probe.phase === 4) {
          probe.tick++
          if (probe.tick >= 2) {
            const fm = probe.fm
            fm.tabs = fm.tabs.slice(0, 1)
            fm.activeTabId = fm.tabs[0].id
            fm._rootBrowsePath = "/run/vibranium/admin"
            fm.dir = fm._rootBrowsePath + "/home"
            fm._deviceBusyKey = "dev-busy"
                        fm.devices = [
              { label: "Internal", device: "dev-busy", path: "/mnt/internal",
                icon: "hard-drive", removable: false, mounted: true,
                freeBytes: 50, totalBytes: 100 },
              { label: "USB stick", device: "dev-usb", path: "",
                icon: "hard-drive", removable: true, mounted: false },
              { label: "Old USB", device: "dev-hidden", path: "",
                icon: "hard-drive", removable: true, mounted: false }
            ]
            fm.hiddenDeviceKeys = ["dev-hidden"]
            // Keep the fixture independent of any phone the host has attached.
            fm.networkConnected = []
            fm.networkDiscovered = []
            fm.capsOn = true
            fm.prompt = { kind: "delete", title: "Delete permanently", message: "Passphrase",
              input: true, sensitive: true, placeholder: "Passphrase", accept: "Delete",
              danger: true }
            fm.promptOpen = true
            const rootBanner = probe.findNamed(fm.window?.contentItem, "fileManagerRootBanner")
            probe.kv("rootBannerInitial", rootBanner ? rootBanner.height : -1)
            probe.phase = 5
            probe.tick = 0
            return
          }
        }
        if (probe.phase === 5) {
          probe.tick++
          const fm = probe.fm
          if (probe.tick === 1) {
            const content = fm.window?.contentItem
            const rootBanner = probe.findNamed(content, "fileManagerRootBanner")
            const accept = probe.findNamed(content, "fileManagerPromptAccept")
            probe.kv("promptRevealMoving", fm.promptReveal > 0.001
              && fm.promptReveal < 0.999)
            probe.kv("promptAcceptColorAnimationOff", accept !== null
              && accept.animationsEnabled === false)
            probe.acceptColorStart = accept ? String(accept.color) : ""
            probe.kv("promptAcceptColorStart", probe.acceptColorStart)
          }
          if (probe.tick === 3) {
            const content = fm.window?.contentItem
            const field = probe.findNamed(content, "fileManagerPromptField")
            const rootBanner = probe.findNamed(content, "fileManagerRootBanner")
            probe.kv("rootBannerGrowing", rootBanner !== null
              && rootBanner.height > 0.5 && rootBanner.height < 27.5)
            probe.kv("promptFieldFound", field !== null)
            probe.kv("promptSensitive", field !== null && field.sensitive === true)
            probe.kv("promptCaps", field !== null && field.capsActive === true)
            probe.kv("promptMasked", field !== null && field.echoMode === TextInput.Password)
            probe.kv("rootBannerFound", rootBanner !== null)
          }
          if (probe.tick === 13) {
            const content = fm.window?.contentItem
            const rootBanner = probe.findNamed(content, "fileManagerRootBanner")
            const deviceBar = probe.findNamed(content, "fileManagerDeviceProgress")
            probe.kv("promptRevealEnd", fm.promptReveal)
            probe.kv("rootBannerHeight", rootBanner ? rootBanner.height : -1)
            probe.kv("rootBannerVisible", rootBanner !== null && rootBanner.visible)
            const rootLabel = probe.findNamed(content, "fileManagerRootLabel")
            const rootPath = probe.findNamed(content, "fileManagerRootPath")
            const rootExit = probe.findNamed(content, "fileManagerRootExit")
            const rootIcon = probe.findNamed(content, "fileManagerRootIcon")
            const header = probe.findNamed(content, "fileManagerHeader")
            const body = probe.findNamed(content, "fileManagerBody")
            const preview = probe.findNamed(content, "fileManagerPreview")
            probe.kv("rootBannerContentCentered", rootLabel !== null && rootExit !== null
              && rootLabel.parent !== null
              && Math.abs(rootLabel.parent.y + rootLabel.parent.height / 2
                - (rootBanner ? rootBanner.height : 0) / 2) < 1)
            probe.kv("rootBannerMessage", rootLabel !== null
              && rootLabel.text === "Root mode is active. Be careful with your actions!")
            probe.kv("rootBannerKeepsIcon", rootIcon !== null)
            probe.kv("rootBannerHidesPath", rootPath === null)
            probe.kv("rootBannerActionAtEnd", rootExit !== null && rootBanner !== null
              && rootExit.x > rootBanner.width * 0.6
              && rootExit.x + rootExit.width <= rootBanner.width + 1)
            probe.kv("rootBannerTopGap", rootBanner !== null && header !== null
              && rootBanner.y >= header.y + header.height + 0.5)
            probe.kv("previewNotPushed", preview !== null && body !== null
              && preview.y < 1)
            // Root mode is tab state, not window state: the active tab stores
            // its own virtual base and a new tab never inherits it by accident.
            const rootBase = fm._rootBrowsePath
            fm._syncTabLocation()
            probe.kv("perTabRootState", String(fm.tabs[0]?.rootPath ?? "") === rootBase)
            probe.kv("rootOwnerScoped", fm._rootOwnerForPath(rootBase + "/etc") === rootBase
              && fm._rootOwnerForPath("/etc") === "")
            probe.kv("newTabsUnrootAdminPaths",
              fm._unrootedLocation(rootBase + "/etc") === "/etc"
              && fm._unrootedLocation("/tmp") === "/tmp")
            const relocated = fm._relocateListing({
              dir: rootBase + "/etc",
              entries: [{ name: "a", path: rootBase + "/etc/a" }],
              rows: [{ name: "a", path: rootBase + "/etc/a" }]
            }, rootBase + "/etc", "/etc")
            probe.kv("rootListingRelocates", relocated.dir === "/etc"
              && relocated.entries[0].path === "/etc/a"
              && relocated.rows[0].path === "/etc/a")
            probe.kv("rootTabTitleUsesOwnState",
              fm._tabTitle({ dir: rootBase + "/etc", rootPath: rootBase }) === "etc")
            fm._splitRootBrowsePath = rootBase
            fm.splitDir = rootBase + "/etc"
            probe.kv("splitRootState", fm.splitRootBrowseActive
              && fm.splitDisplayPath === "/etc")
            probe.kv("splitRootCrumbs",
              fm._buildCrumbs(rootBase + "/etc", true, rootBase)
                .map(crumb => crumb.label).join("/") === "//etc")
            fm.splitDir = ""
            fm._splitRootBrowsePath = ""
            const audioRows = fm._mediaRowsFromInfo({
              kind: "audio", format: "MPEG-4", audio: "AAC",
              artist: "Artist Name", title: "Track Name", album: "Album Name",
              year: "2019", description: "Liner notes", durationMs: 245000,
              width: 600, height: 600, channels: 2, sampleRate: 48000,
              frameRate: 24, bitRate: 320000 })
            probe.kv("mediaAudioLabels", audioRows.map(row => row.label).join(","))
            probe.kv("mediaAudioValues", audioRows.map(row => row.value).join("|"))
            probe.kv("mediaDurationDetail",
              fm._formatMediaDuration(3723000) === "1:02:03")
            probe.kv("mediaAudioDetail", audioRows.some(row =>
              row.label === "Audio" && row.value.includes("2 channels")
              && row.value.includes("48 kHz")))
            probe.kv("mediaAudioNoResolution", !audioRows.some(row =>
              row.label === "Resolution")
              && !audioRows.some(row => row.label === "Bitrate"))
            const videoRows = fm._mediaRowsFromInfo({
              kind: "video", container: "MPEG-4", format: "MPEG-4",
              video: "AVC", audio: "AAC",
              title: "Video title", description: "Video description",
              durationMs: 3723000, width: 1920, height: 1080,
              bitRate: 145092, streamBitRate: 120000 })
            probe.kv("mediaVideoLabels", videoRows.map(row => row.label).join(","))
            probe.kv("mediaVideoDetail", videoRows.some(row =>
              row.label === "Stream bandwidth" && row.value === "120 kbps")
              && videoRows.some(row => row.label === "Container type"
                && row.value === "MPEG-4"))
            probe.kv("mediaVideoResolution", videoRows.some(row =>
              row.label === "Resolution" && row.value === "1920 x 1080")
              && videoRows.some(row =>
                row.label === "Codec" && row.value === "AVC"))
            const imageRows = fm._mediaRowsFromInfo({
              kind: "image", format: "PNG", width: 320, height: 180 })
            probe.kv("mediaImageRows", imageRows.map(row => row.label).join(","))
            probe.kv("previewNeverShowsText", typeof fm.previewText === "undefined"
              && probe.findNamed(content, "fileManagerPreviewText") === null)
            probe.kv("numpadHomeShortcut",
              fm._isNumpadHome({ key: Qt.Key_Home, modifiers: Qt.KeypadModifier })
              && !fm._isNumpadHome({ key: Qt.Key_Home, modifiers: Qt.NoModifier })
              && !fm._isNumpadHome({ key: Qt.Key_End, modifiers: Qt.KeypadModifier }))
            const sideBorder = probe.findNamed(content, "fileManagerSidebarBorder")
            const previewBorder = probe.findNamed(content, "fileManagerPreviewBorder")
            probe.kv("sidepanelBorders", sideBorder !== null && previewBorder !== null
              && sideBorder.visible && previewBorder.visible
              && sideBorder.width >= 1 && previewBorder.width >= 1
              && sideBorder.z >= 2 && previewBorder.z >= 2)
            probe.kv("borderGeometry", [sideBorder ? String(sideBorder.visible)
              + "/" + sideBorder.width + "/" + sideBorder.z : "null",
              previewBorder ? String(previewBorder.visible) + "/"
              + previewBorder.width + "/" + previewBorder.z : "null",
              probe.fm.compactLayout])
            probe.kv("errorSummaryHidesZeroCounts",
              fm._operationSummaryLine({ summary: { files: 0, folders: 0,
                bytes: 0, durationMs: 0 } }, "") === "")
            probe.kv("errorSummaryKeepsCounts",
              fm._operationSummaryLine({ summary: { files: 1, folders: 2 } }, "")
                === "1 file • 2 folders")
            probe.kv("rootDisplayPath", fm.rootDisplayPath)
            probe.kv("tabStripOneTabCorrect", probe.fm.splitOpen
              ? probe.tabStrip.height > 35.5 : probe.tabStrip.height < 0.5)
            probe.kv("tabStripShownForSplit", !probe.fm.splitOpen
              || probe.tabStrip.height > 35.5)
            const branchTabs = fm.tabs.length
            const mountedRows = probe.findAllNamed(content, "fileManagerDeviceRow")
            const mounted = mountedRows.find(row => row.path === "/mnt/internal")
            if (mounted) mounted.middleClicked()
            probe.kv("deviceMiddleClickTab", mounted !== undefined
              && fm.tabs.length === branchTabs + 1)
            fm.tabs = fm.tabs.slice(0, branchTabs)
            fm.activeTabId = fm.tabs[0].id
            probe.kv("fixedDevices", fm.fixedDevices.length)
            probe.kv("removableDevices", fm.removableDevices.length)
            probe.kv("hiddenDevicesFiltered", fm.removableDevices.length === 1)
            fm.showHiddenDevices = true
            probe.kv("hiddenDevicesRevealed", fm.removableDevices.length === 2)
            const accept = probe.findNamed(content, "fileManagerPromptAccept")
            probe.kv("promptAcceptColorAnimationOn", accept !== null
              && accept.animationsEnabled === true)
            probe.kv("promptAcceptColorEnd", accept ? String(accept.color) : "")
            probe.kv("promptAcceptColorStable", accept !== null
              && probe.acceptColorStart === String(accept.color))
            probe.kv("deviceBusyBar", deviceBar !== null && deviceBar.visible
              && deviceBar.indeterminate === true)
            probe.kv("deviceBarState", [deviceBar !== null,
              deviceBar ? deviceBar.visible : false,
              deviceBar ? deviceBar.indeterminate : false,
              probe.fm.compactLayout])
            probe.kv("bookmarkFolderIcon", fm._bookmarkIcon({ path: "/home/x" }))
            probe.kv("bookmarkFileIcon", fm._bookmarkIcon({ path: "/home/f.txt" }))
            fm._closePrompt()
            fm._openColumnsMenu({ x: 0, y: 0 })
            probe.kv("columnMenuEntries", fm._menuEntries.length)
            probe.kv("columnMenuChecked", fm._menuEntries.length === 9
              && fm._menuEntries.every(entry => entry.indicator === "check"))
            probe.kv("columnMenuKeys", fm._menuEntries.map(entry => entry.payload).join(","))
            probe.kv("columnValuePermissions",
              fm._detailColumnText({ permissions: "rw-r--r--" }, "permissions"))
            probe.kv("columnValueOctal", fm._detailColumnText({ octal: "0644" }, "octal"))
            probe.kv("columnValuePath",
              fm._detailColumnText({ isSymlink: true, target: "../target" }, "path"))
            probe.kv("columnValueNotSymlink",
              fm._detailColumnText({ isSymlink: false, target: "../target" }, "path") === "")
            fm._closeMenus()

            // A file menu keeps only actions that apply to a file; folder-only
            // entries are omitted rather than dimmed.
            fm._rootBrowsePath = ""
            fm.dir = "/tmp"
            fm.baseEntries = [
              { name: "file.txt", path: "/tmp/file.txt", isDir: false, size: 1,
                modified: 1, hidden: false, kind: "text", typeLabel: "Text" },
              { name: "folder", path: "/tmp/folder", isDir: true, size: 0,
                modified: 1, hidden: false, kind: "folder", typeLabel: "Folder" }
            ]
            fm._rebuild()
            fm.selectedPaths = ["/tmp/file.txt"]
            const fileMenu = fm._rowEntry().map(entry => entry.payload)
            probe.kv("fileMenuHidesFolderActions",
              fileMenu.indexOf("openNewTab") < 0
              && fileMenu.indexOf("rootBrowse") < 0
              && fileMenu.indexOf("terminal") < 0)
            fm.selectedPaths = ["/tmp/folder"]
            // The folder actions live under the Open in parent now, so the
            // check walks the cascade instead of the top-level labels.
            const folderMenu = []
            const collectPayloads = list => {
              for (const entry of list) {
                if (entry.separator === true) continue
                folderMenu.push(entry.payload)
                if (entry.cascade) collectPayloads(entry.cascade)
              }
            }
            collectPayloads(fm._rowEntry())
            probe.kv("folderMenuKeepsFolderActions",
              folderMenu.indexOf("openNewTab") >= 0
              && folderMenu.indexOf("rootBrowse") >= 0
              && folderMenu.indexOf("terminal") >= 0)
            probe.kv("folderMenuAddsBookmark",
              folderMenu.indexOf("addBookmark") >= 0)
            const folderEntries = fm._rowEntry()
            const openInAt = folderEntries.findIndex(entry => entry.payload === "openIn")
            const rootAt = folderEntries.findIndex(entry => entry.payload === "rootBrowse")
            const bookmarkAt = folderEntries.findIndex(entry => entry.payload === "addBookmark")
            // Open in, Open as Root and the bookmark action are one
            // uninterrupted root-level section.
            probe.kv("folderActionSection", openInAt >= 0
              && rootAt === openInAt + 1 && bookmarkAt === rootAt + 1
              && folderEntries[rootAt].separator !== true
              && folderEntries[bookmarkAt].separator !== true)

            // Root browsing exposes the same write actions; only the Trash is
            // absent because root deletion is permanent.
            fm._rootBrowsePath = "/run/vibranium/admin"
            fm.dir = "/run/vibranium/admin/tmp"
            fm.baseEntries = [{ name: "folder", path: "/run/vibranium/admin/tmp/folder",
              isDir: true, size: 0, modified: 1, hidden: false, kind: "folder",
              typeLabel: "Folder" }]
            fm._rebuild()
            fm.selectedPaths = ["/run/vibranium/admin/tmp/folder"]
            const rootMenu = fm._rowEntry().map(entry => entry.payload)
            probe.kv("rootMenuWrites", rootMenu.indexOf("cut") >= 0
              && rootMenu.indexOf("copy") >= 0
              && rootMenu.indexOf("rename") >= 0
              && rootMenu.indexOf("duplicate") >= 0
              && rootMenu.indexOf("delete") >= 0
              && rootMenu.indexOf("trash") < 0)
            const rootEmptyEntries = fm._emptyMenuEntries()
            const rootEmpty = rootEmptyEntries.map(entry => entry.payload)
            probe.kv("rootEmptyWrites", rootEmpty.indexOf("mkdir") >= 0
              && rootEmpty.indexOf("newfile") >= 0
              && rootEmpty.indexOf("paste") >= 0)
            probe.kv("rootEmptyCreates", rootEmptyEntries
              .filter(entry => entry.payload === "mkdir" || entry.payload === "newfile")
              .every(entry => entry.enabled !== false))

            // A phone in MTP mode is writable but has no Trash: the row menu
            // and the Delete key both delete permanently.
            fm._rootBrowsePath = ""
            fm.dir = "mtp://[usb:001,042]/"
            fm.baseEntries = [{ name: "Camera", path: "mtp://[usb:001,042]/Camera",
              isDir: true, size: 0, modified: 1, hidden: false, kind: "folder",
              typeLabel: "Folder", writable: true }]
            fm._rebuild()
            fm.selectedPaths = ["mtp://[usb:001,042]/Camera"]
            const remoteDelete = fm._rowEntry().find(entry => entry.payload === "delete")
            probe.kv("remoteMenuDeletes", remoteDelete !== undefined
              && remoteDelete.enabled !== false)
            fm._trashSelection()
            probe.kv("remoteDeleteConfirms", fm.promptOpen === true
              && String(fm.prompt?.kind ?? "") === "delete")
            fm._closePrompt()
            fm._rootBrowsePath = ""
            fm.dir = "/tmp"
            fm.baseEntries = [
              { name: "file.txt", path: "/tmp/file.txt", isDir: false, size: 1,
                modified: 1, hidden: false, kind: "text", typeLabel: "Text" },
              { name: "folder", path: "/tmp/folder", isDir: true, size: 0,
                modified: 1, hidden: false, kind: "folder", typeLabel: "Folder" }
            ]
            fm.selectedPaths = ["/tmp/folder"]
            fm._rebuild()

            // A folder the backend marked read-only must not offer creation.
            fm.dirWritable = false
            const readOnlyEntries = fm._emptyMenuEntries()
            probe.kv("readOnlyCreateDisabled", readOnlyEntries
              .filter(entry => entry.payload === "mkdir" || entry.payload === "newfile")
              .every(entry => entry.enabled === false))
            fm.dirWritable = true
            probe.kv("writableCreateEnabled", fm._emptyMenuEntries()
              .filter(entry => entry.payload === "mkdir" || entry.payload === "newfile")
              .every(entry => entry.enabled !== false))
            fm.dirWritable = true

            const bookmarks = probe.findNamed(content, "fileManagerBookmarks")
            probe.kv("bookmarkDropTarget", bookmarks !== null)
            probe.kv("bookmarkPanelGrows", bookmarks !== null
              && bookmarks.height !== 156
              && bookmarks.height > 36
              && probe.findNamed(content, "fileManagerBookmarkResize") === null)
            if (bookmarks !== null) {
              const center = bookmarks.mapToItem(content,
                bookmarks.width / 2, bookmarks.height / 2)
              probe.kv("bookmarkDropHit", fm._bookmarkDropAt(center.x, center.y))
              probe.kv("bookmarkDropSlot", fm._bookmarkDropIndex >= 0
                && fm._bookmarkDropIndex <= fm.bookmarkedRows.length
                && fm._bookmarkDropLineY >= 36)
              probe.kv("bookmarkDropMiss", !fm._bookmarkDropAt(-20, -20))
              fm._bookmarkDropAt(center.x, center.y)
              const dropLine = probe.findNamed(content, "fileManagerBookmarkDropLine")
              fm._dragPath = "/home/x"
              fm._bookmarkDragHot = true
              probe.kv("bookmarkDropHighlight", bookmarks.border.width === 0
                && bookmarks.color.a === 0
                && dropLine !== null && dropLine.visible && dropLine.y >= 36)
              probe.kv("bookmarkDropGeometry", [bookmarks.border.width,
                bookmarks.color.a, dropLine !== null,
                dropLine ? dropLine.visible : false,
                dropLine ? dropLine.y : -1, probe.fm.compactLayout])
              fm._bookmarkDragHot = false
              fm._dragPath = ""
            }
            probe.kv("bookmarkInsertAnimation",
              typeof fm._bookmarkNewPath === "string")

            // A drop destination is the folder under the pointer. A folder
            // that holds a dragged entry, the entry's own folder, and an
            // empty path are not destinations.
            fm._dragPaths = ["/tmp/folder"]
            probe.kv("dragDropFolderRejectsSelf",
              !fm._dragDropFolderValid("/tmp/folder")
              && !fm._dragDropFolderValid("/tmp/folder/child"))
            fm._dragPaths = ["/tmp/folder/a.txt", "/tmp/folder/b.txt"]
            probe.kv("dragDropFolderRejectsOwnParent",
              !fm._dragDropFolderValid("/tmp/folder"))
            fm._dragPaths = ["/tmp/folder/a.txt"]
            probe.kv("dragDropFolderAcceptsFolders",
              fm._dragDropFolderValid("/tmp/other")
              && fm._dragDropFolderValid("/tmp/folder/child")
              && !fm._dragDropFolderValid(""))
            fm._dragPaths = []

            const deviceRows = probe.findAllNamed(content, "fileManagerDeviceRow")
            probe.kv("deviceRowsUniform", deviceRows.length === 3
              && deviceRows.every(row => row.height === 36))
            const deviceColumns = probe.findAllNamed(content, "fileManagerDeviceColumn")
            probe.kv("deviceRowGaps", deviceColumns.length === 2
              && deviceColumns.every(column => column.rowGap === 2
                && column.unit === 38))
            probe.kv("deviceTooltipSide", deviceRows.length > 0
              && deviceRows.every(row => row.tipSide === "top"))
            const toastCard = probe.findLastNamed(content, "fileManagerToast")
            probe.kv("toastHoverHandler", toastCard !== null)
            probe.kv("deviceReorder",
              fm._reorderDeviceKeys(["a", "b", "c"], 0, 2).join(",") === "b,c,a"
              && fm._reorderDeviceKeys(["a", "b", "c"], 2, 0).join(",") === "c,a,b")
            probe.kv("backSelectsChild",
              fm._backSelection("/home", "/home/Pictures") === "/home/Pictures"
              && fm._backSelection("/home", "/etc") === "")

            fm.selectedPaths = ["/tmp/file.txt"]
            fm.selectedPath = "/tmp/file.txt"
            fm.anchorIndex = 1
            fm._moveSelection(-1, 0x02000000)
            probe.kv("shiftArrowSelection", fm.selectedPaths.length === 2
              && fm.selectedPath === "/tmp/folder")
            fm._moveSelection(1, 0)
            probe.kv("arrowSelection", fm.selectedPath === "/tmp/file.txt")

            fm.selectedPaths = ["/tmp/file.txt"]
            fm.selectedPath = "/tmp/file.txt"
            probe.kv("statusFileInfo", fm.selectedStatusText.indexOf("file.txt") >= 0
              && fm.selectedStatusText.indexOf("bytes") >= 0)
            fm._renameSelection()
            probe.kv("renameStartsImmediately",
              fm.renamingPath === "/tmp/file.txt" && fm.renameDraft === "file.txt")
            if (fm.listViewRef !== null) {
              const listMax = Math.max(0, fm.listViewRef.contentHeight - fm.listViewRef.height)
              fm.listViewRef.contentY = listMax + 500
              fm._clampScroll()
              probe.kv("scrollClamped", fm.listViewRef.contentY <= listMax + 0.5)
              fm._resetScroll()
              probe.kv("scrollReset", fm.listViewRef.contentY === 0)
            }
            fm.selectedPaths = ["/tmp/folder"]
            fm.selectedPath = "/tmp/folder"
            probe.kv("statusFolderInfo", fm.selectedStatusText.indexOf("folder") >= 0
              && fm.selectedStatusText.indexOf("Folder") < 0
              && fm.selectedStatusParts.length === 1)
            // Two rows with the same display name but different identities must
            // be independently selectable, and every request family must carry
            // the chosen row's key rather than resolving the name again.
            const savedRows = fm.rows
            const savedSelectedPaths = fm.selectedPaths
            const savedSelectedKeys = fm.selectedKeys
            fm.rows = [
              { path: "/tmp/a\ufffd.bin", pathKey: "key-first",
                name: "a\ufffd.bin", isDir: false },
              { path: "/tmp/a\ufffd.bin", pathKey: "key-second",
                name: "a\ufffd.bin", isDir: false }
            ]
            fm.selectedKeys = ["key-second"]
            fm.selectedPaths = ["/tmp/a\ufffd.bin"]
            const keyedRename = fm._prepareArgs({ path: "key-second", name: "x" })
            const keyedDelete = fm._prepareArgs({ paths: ["key-second"] })
            const keyedCopy = fm._prepareArgs({ sources: ["key-second"],
              destination: "/tmp" })
            probe.kv("keyedMutationArguments",
              keyedRename.pathKey === "key-second"
              && keyedDelete.paths[0].pathKey === "key-second"
              && keyedCopy.sources[0].pathKey === "key-second")
            probe.kv("independentCollisionSelection",
              fm.selectedCount === 1 && fm._selectedRows.length === 1
              && fm._selectedRows[0].pathKey === "key-second")
            fm.rows = savedRows
            fm.selectedKeys = savedSelectedKeys
            fm.selectedPaths = savedSelectedPaths
            const priorInfoPath = fm._selectionInfoPath
            const priorChildCount = fm._selectionChildCount
            fm._selectionInfoPath = "/tmp/folder"
            fm._selectionChildCount = 0
            probe.kv("statusHidesZeroItems", !/0 items/.test(fm.selectedStatusText))
            fm._selectionInfoPath = priorInfoPath
            fm._selectionChildCount = priorChildCount
            fm.selectedPaths = ["/tmp/file.txt"]
            fm.selectedPath = "/tmp/file.txt"
            fm.dirOwner = "alice"
            const ownerLabel = probe.findNamed(content, "fileManagerStatusOwner")
            const ownerIcon = probe.findNamed(content, "fileManagerStatusOwnerIcon")
            probe.kv("statusOwnerModule", ownerLabel !== null
              && ownerLabel.text === "alice" && ownerIcon !== null
              && ownerIcon.name === "music-artist")
            const statusLabel = probe.findNamed(content, "fileManagerStatusSelectedLabel")
            const statusIcon = probe.findNamed(content, "fileManagerStatusSelectedIcon")
            const statusModule = probe.findNamed(content, "fileManagerStatusSelection")
            const statusSeparators = probe.findAllNamed(content,
              "fileManagerStatusSeparator")
            // Right-side modules carry text only: the leading glyph and the
            // spacing it reserved are gone, so the first painted child is the
            // first status part rather than an icon.
            probe.kv("statusSelectionModule", statusLabel !== null
              && statusIcon === null && statusModule !== null
              && statusModule.width <= statusModule.room + 0.5
              && statusSeparators.every(separator => separator.text === "|")
              && statusSeparators.length === Math.max(0,
                fm.selectedStatusParts.length - 1))

            const longRow = { name: "a-very-long-report-name-that-keeps-going-and-going-and-going-and-going-and-going-and-going-and-going-and-going-and-going-and-going-and-going-and-going.txt",
              path: "/tmp/long-report.txt", isDir: false, size: 2048, modified: 1,
              hidden: false, kind: "text", typeLabel: "Text" }
            fm.baseEntries = [longRow]
            fm._rebuild()
            fm.selectedPaths = [longRow.path]
            fm.selectedPath = longRow.path
            const longLabel = probe.findNamed(content, "fileManagerStatusSelectedLabel")
            probe.kv("statusLongNameElided", longLabel !== null
              && longLabel.width + 0.5 < longLabel.implicitWidth
              && longLabel.elide === Text.ElideMiddle)

            const priorPreview = fm.prefs.preview
            FileManagerApp.setPref("preview", false)
            const linkRow = { name: "shortcut", path: "/tmp/shortcut",
              isDir: false, size: 0, modified: 1, hidden: false,
              kind: "file", typeLabel: "Link", isSymlink: true,
              target: "/tmp/target.txt", broken: false }
            fm.baseEntries = [linkRow]
            fm._rebuild()
            fm.selectedPaths = [linkRow.path]
            fm.selectedPath = linkRow.path
            const targetLabel = probe.findNamed(content,
              "fileManagerStatusSelectedTarget")
            const linkSeparators = probe.findAllNamed(content,
              "fileManagerStatusSeparator")
            probe.kv("statusSymlinkTarget", fm.selectedStatusParts.length === 2
              && fm.selectedStatusParts[1].text === "-> /tmp/target.txt"
              && fm.selectedStatusParts[1].italic === true
              && targetLabel !== null
              && targetLabel.text === "-> /tmp/target.txt"
              && targetLabel.font.italic === true
              && linkSeparators.length === 0)

            FileManagerApp.setPref("preview", true)
            probe.kv("statusSymlinkTargetHiddenWithPreview",
              fm.selectedStatusParts.length === 1)

            FileManagerApp.setPref("preview", false)
            const brokenRow = { name: "broken-link", path: "/tmp/broken-link",
              isDir: false, size: 0, modified: 1, hidden: false,
              kind: "file", typeLabel: "Link", isSymlink: true,
              target: "/tmp/missing", broken: true }
            fm.baseEntries = [brokenRow]
            fm._rebuild()
            fm.selectedPaths = [brokenRow.path]
            fm.selectedPath = brokenRow.path
            const brokenTarget = probe.findNamed(content,
              "fileManagerStatusSelectedTarget")
            const brokenName = probe.findNamed(content,
              "fileManagerStatusSelectedLabel")
            const brokenIcon = probe.findNamed(content,
              "fileManagerStatusSelectedIcon")
            probe.kv("statusBrokenSymlink", fm.selectedStatusParts.length === 2
              && fm.selectedStatusParts[0].broken !== true
              && fm.selectedStatusParts[1].target === true
              && brokenTarget !== null
              && String(brokenTarget.color) === String(Ui.tint("red", 0.6))
              && brokenName !== null
              && String(brokenName.color) === String(Ui.tint("foreground_0", 0.78))
              // The right module is text-only now; the target's red is the
              // only colour cue there.
              && brokenIcon === null)
            FileManagerApp.setPref("preview", priorPreview === true)

            const zeroFile = { name: "empty.txt", path: "/tmp/empty.txt",
              isDir: false, size: 0, modified: 1, hidden: false,
              kind: "text", typeLabel: "" }
            const secondFolder = { name: "folder2", path: "/tmp/folder2",
              isDir: true, size: 0, modified: 1, hidden: false,
              kind: "folder", typeLabel: "Folder" }
            fm.baseEntries = [zeroFile, secondFolder,
              { name: "folder", path: "/tmp/folder", isDir: true, size: 0,
                modified: 1, hidden: false, kind: "folder", typeLabel: "Folder" }]
            fm._rebuild()
            fm.selectedPaths = ["/tmp/empty.txt"]
            fm.selectedPath = "/tmp/empty.txt"
            probe.kv("statusHidesZeroBytes", !/0 B|0 bytes/.test(fm.selectedStatusText))
            fm.selectedPaths = ["/tmp/folder", "/tmp/folder2"]
            fm.selectedPath = "/tmp/folder2"
            probe.kv("statusHidesZeroCounts", !/0 files|0 folders|0 B/.test(
              fm.selectedStatusText))

            fm.baseEntries = [
              { name: "file.txt", path: "/tmp/file.txt", isDir: false, size: 1,
                modified: 1, hidden: false, kind: "text", typeLabel: "Text" },
              { name: "folder", path: "/tmp/folder", isDir: true, size: 0,
                modified: 1, hidden: false, kind: "folder", typeLabel: "Folder" }
            ]
            fm._rebuild()
            fm.selectedPaths = ["/tmp/file.txt"]
            fm.selectedPath = "/tmp/file.txt"
            fm._confirmDelete()
            probe.kv("deletePromptAccent", fm.prompt.messageFormat === "rich"
              && fm.prompt.message.indexOf("file.txt") >= 0
              && fm.prompt.message.indexOf("<u>") >= 0
              && fm.prompt.message.indexOf("</u>") >= 0)
            fm._closePrompt()

            // A running compression names its target in the accent color; the
            // settled card must drop that markup for its plain result label.
            const tail = probe.findNamed(fm.window?.contentItem, "fileManagerZebraTail")
            const stripes = tail ? tail.children.filter(item =>
              item.height === fm.rowHeight) : []
            probe.kv("zebraTailStripes", tail !== null && tail.visible
              && stripes.length > 2 && stripes[0].y === 0
              && stripes[1].y === fm.rowHeight
              && String(stripes[0].color) !== String(stripes[1].color))

            const detailsHeader = probe.findNamed(fm.window?.contentItem,
              "fileManagerDetailsHeader")
            const detailsList = probe.findNamed(fm.window?.contentItem,
              "fileManagerList")
            probe.kv("detailsHeaderReveal", detailsHeader !== null
              && detailsHeader.visible
              && Math.abs(detailsHeader.height - fm.rowHeight) < 0.5
              && detailsList !== null
              && Math.abs(detailsList.y
                - (detailsHeader.y + detailsHeader.height)) < 0.5)

            probe.kv("detailColumnDash",
              fm._detailColumnDisplay({ isDir: true, size: 12 }, "size") === ""
              && fm._detailColumnDisplay({ isDir: false, typeLabel: "PNG" }, "type") === "PNG"
              && fm._detailColumnDisplay({ isDir: false }, "permissions") === "-"
              && fm._detailColumnDisplay({ isDir: false, isSymlink: false,
                target: "../x" }, "path") === ""
              && fm._detailColumnDisplay({ isDir: false, isSymlink: true }, "path") === "-"
              && fm._detailColumnDisplay({ isDir: false, size: 0 }, "size") === "0 B")

            probe.kv("compressionTitle",
              fm._operationTitle({ kind: "archiveCompress", running: true,
                slot: "archive", archiveName: "Trip & 2026.zip" })
                  === "Compressing <font color=\"" + String(Ui.solid("accent"))
                    + "\">Trip &amp; 2026.zip</font>"
              && fm._operationTitle({ kind: "archiveCompress", running: false,
                slot: "archive", archiveName: "Trip.zip", label: "Archive created" })
                  === "Archive created"
              && fm._operationTitleRich({ kind: "archiveCompress", running: true,
                archiveName: "Trip.zip" }) === true
              && fm._operationTitleRich({ kind: "archiveCompress", running: false,
                archiveName: "Trip.zip" }) === false)

            // A multi-selection may open files, but never several folders.
            const openFolder = { name: "one", path: "/tmp/one", isDir: true,
              size: 0, modified: 1, hidden: false, kind: "folder",
              typeLabel: "Folder" }
            const otherFolder = { name: "two", path: "/tmp/two", isDir: true,
              size: 0, modified: 1, hidden: false, kind: "folder",
              typeLabel: "Folder" }
            fm.baseEntries = [openFolder, otherFolder]
            fm._rebuild()
            fm.selectedPaths = [openFolder.path, otherFolder.path]
            fm.selectedPath = otherFolder.path
            const folderMenuEntries = fm._rowEntry()
            probe.kv("multiFolderOpenHidden",
              !folderMenuEntries.some(entry => entry.payload === "open"))
            fm.selectedPaths = [openFolder.path]
            fm.selectedPath = openFolder.path
            const singleFolderMenu = fm._rowEntry()
            const openAt = singleFolderMenu.findIndex(entry => entry.payload === "open")
            const pickerAt = singleFolderMenu.findIndex(entry =>
              entry.payload === "openWith")
            // Open with belongs to the open action itself; the folder-only
            // actions keep their separator behind it and open through the
            // consolidated Open in parent.
            probe.kv("openActionSeparated", openAt >= 0
              && pickerAt === openAt + 1
              && singleFolderMenu[openAt + 2]?.separator === true
              && singleFolderMenu[openAt + 3]?.label === "Open in"
              && singleFolderMenu[openAt + 4]?.label === "Open as Root"
              && singleFolderMenu[openAt + 4]?.separator !== true
              && singleFolderMenu[openAt + 3]?.cascade?.some(child =>
                child.payload === "openNewTab")
              && !singleFolderMenu[openAt + 3]?.cascade?.some(child =>
                child.payload === "rootBrowse"))
            fm.selectedPaths = [openFolder.path, otherFolder.path]
            fm.selectedPath = otherFolder.path
            const beforeMultiOpen = fm.dir
            fm._openSelected()
            probe.kv("multiFolderOpenStaysPut", fm.dir === beforeMultiOpen)
            probe.kv("emptyMenuHasNoRefresh", fm._emptyMenuEntries()
              .every(entry => entry.payload !== "refresh"))

            // Type direction changes the type groups, not the filename order
            // inside a group.
            probe.originalSortKey = fm.prefs.sortKey
            probe.originalSortDescending = fm.prefs.sortDescending
            probe.originalFoldersFirst = fm.prefs.foldersFirst
            FileManagerApp.setPref("foldersFirst", true)
            FileManagerApp.setPref("sortKey", "name")
            FileManagerApp.setPref("sortDescending", false)
            fm.baseEntries = [
              { name: "z.txt", path: "/tmp/z.txt", isDir: false, size: 1,
                modified: 30, hidden: false, kind: "text", typeLabel: "Text" },
              { name: "a.png", path: "/tmp/a.png", isDir: false, size: 1,
                modified: 10, hidden: false, kind: "image", typeLabel: "PNG" },
              { name: "y.txt", path: "/tmp/y.txt", isDir: false, size: 1,
                modified: 20, hidden: false, kind: "text", typeLabel: "Text" },
              { name: "m-folder", path: "/tmp/m-folder", isDir: true, size: 0,
                modified: 1, hidden: false, kind: "folder", typeLabel: "Text" }
            ]
            fm._rebuild()
            fm._setSort("type")
            const typeAscending = fm.rows.map(row => row.name).join(",")
            fm._setSort("type")
            const typeDescending = fm.rows.map(row => row.name).join(",")
            probe.kv("typeSortDirection", typeAscending === "a.png,m-folder,y.txt,z.txt"
              && typeDescending === "m-folder,y.txt,z.txt,a.png")
            fm._setSort("modified")
            const modifiedAscending = fm.rows.map(row => row.name).join(",")
            fm._setSort("modified")
            const modifiedDescending = fm.rows.map(row => row.name).join(",")
            probe.kv("modifiedSortDirection",
              modifiedAscending === "m-folder,a.png,y.txt,z.txt"
              && modifiedDescending === "m-folder,z.txt,y.txt,a.png")
            fm._setSort("name")
            probe.kv("typeSortRestoresFoldersFirst", fm.rows[0]?.name === "m-folder")

            fm.baseEntries = [
              { name: "file.txt", path: "/tmp/file.txt", isDir: false, size: 1,
                modified: 1, hidden: false, kind: "text", typeLabel: "Text" },
              { name: "folder", path: "/tmp/folder", isDir: true, size: 0,
                modified: 1, hidden: false, kind: "folder", typeLabel: "Folder" }
            ]
            fm._rebuild()
            FileManagerApp.setPref("sortKey", probe.originalSortKey)
            FileManagerApp.setPref("sortDescending", probe.originalSortDescending)
            FileManagerApp.setPref("foldersFirst", probe.originalFoldersFirst)

            fm.searchOpen = true
            fm.searchEntries = [
              { name: "result.txt", path: "/tmp/result.txt", isDir: false, size: 1,
                modified: 1, hidden: false, kind: "text", typeLabel: "Text" },
              { name: "result-folder", path: "/tmp/result-folder", isDir: true,
                size: 0, modified: 1, hidden: false, kind: "folder",
                typeLabel: "Folder" }
            ]
            fm._rebuild()
            fm.selectedPaths = []
            fm.selectedPath = ""
            fm._searchNavKey(Qt.Key_Down, 0)
            probe.kv("searchArrowSelection", fm.selectedPath === (fm.rows.length > 0
              ? fm.rows[0].path : ""))
            const searchField = probe.findNamed(content, "fileManagerSearchField")
            probe.kv("searchFieldForwardsArrows", searchField !== null
              && searchField.forwardNavigation === true)
            // The highlighter is what the rich overlay paints, so check the
            // runs it marks rather than a single delegate that may be pooled.
            probe.kv("searchHighlightMarksTheMatch",
              fm._searchMatchHtml("Alpha-report.txt", "REPORT")
                .indexOf(">report</span>") > 0)
            probe.kv("searchHighlightMarksEveryRun",
              fm._searchMatchHtml("abab", "ab").split("<span").length - 1 === 2)
            probe.kv("searchHighlightEscapesMarkup",
              fm._searchMatchHtml("a<b>.txt", "<b>").indexOf("&lt;b&gt;</span>") > 0)
            probe.kv("searchHighlightSkipsNonMatches",
              fm._searchMatchHtml("result.txt", "absent") === "")
            // Search owns a details presentation even when the pane's chosen
            // view is Icons; closing it gives that chosen view back.
            const savedView = FileManagerApp.prefs.view
            FileManagerApp.setPref("view", "icons")
            probe.kv("searchUsesDetailsView", fm.mainViewMode === "details"
              && fm.detailsActive && !fm.listActive
              && fm._viewVisible("details", "main"))
            FileManagerApp.setPref("view", savedView)
            fm.selectedPaths = ["/tmp/result.txt"]
            fm.selectedPath = "/tmp/result.txt"
            probe.kv("searchMenuHasTargetPath",
              fm._rowEntry().some(entry => entry.payload === "openTargetPath"))
            fm.selectedPaths = ["/tmp/result-folder"]
            fm.selectedPath = "/tmp/result-folder"
            probe.kv("searchMenuTargetPathSkipsFolders",
              !fm._rowEntry().some(entry => entry.payload === "openTargetPath"))
            fm.selectedPaths = []
            fm.selectedPath = ""
            fm._closeSearch(false)
            FileManagerApp.setPref("view", "icons")
            probe.kv("closingSearchRestoresView", fm.mainViewMode === "icons"
              && !fm.detailsActive)
            FileManagerApp.setPref("view", savedView)

            const columnsBefore = fm.visibleDetailColumns
            probe.originalSizeWidth = fm.sizeColumnWidth
            probe.originalColumns = fm.prefs.columns
            fm.sizeColumnWidth = 84
            const widthBefore = fm.sizeColumnWidth
            fm._beginColumnResize("size", 100, widthBefore)
            fm._moveColumnResize(130)
            probe.kv("columnResizeApplied", fm.sizeColumnWidth === widthBefore + 30)
            probe.kv("columnResizeWidth", fm.sizeColumnWidth + "/" + widthBefore)
            probe.kv("columnResizeKeepsRepeaterModel",
              fm.visibleDetailColumns === columnsBefore)
            fm._endColumnResize()
            probe.kv("columnResizePersisted",
              Number(fm.prefs.columns.size) === widthBefore + 30)
            const nameWidthBefore = fm.nameColumnWidth
            fm._beginColumnResize("name", 100, nameWidthBefore)
            fm._moveColumnResize(130)
            probe.kv("nameColumnResizeApplied",
              fm.nameColumnWidthPref === Math.min(320, nameWidthBefore + 30)
              && fm.nameColumnWidth >= fm.nameColumnWidthPref)
            fm._endColumnResize()
            probe.kv("nameColumnResizePersisted",
              Number(fm.prefs.columns.name) === fm.nameColumnWidthPref)
            fm.nameColumnWidthPref = Number(probe.originalColumns.name ?? 120)
            // Every column on is wider than this window: the horizontal bar
            // must exist and the header must follow its scroll offset.
            probe.originalColumnVisible = fm.prefs.columnVisible
            FileManagerApp.setPref("columnVisible", {
              size: true, type: true, modified: true, permissions: true,
              octal: true, owner: true, group: true, created: true })
            fm._rebuild()
            probe.phase = 6
            probe.tick = 0
            return
          }
        }
        if (probe.phase === 6) {
          probe.tick++
          const fm = probe.fm
          const content = fm.window?.contentItem
          const view = probe.findNamed(content, "fileManagerList")
          // The offscreen window can take a few frames to lay the listing out;
          // wait for the view itself rather than asserting on a stale delegate
          // chain. A field that never appears still fails on the deadline.
          if (probe.tick >= 2 && view !== null && !view.visible && probe.tick < 40)
            return
          if (probe.tick >= 2) {
            const rowRenames = probe.findAllNamed(content, "fileManagerRowRename")
            const hbar = probe.findNamed(content, "fileManagerHorizontalScroll")
            // Both the inline editor and the full-width table need a layout
            // pass once animations are live; wait for either or the deadline.
            if (probe.tick < 40
                && (!rowRenames.some(field => field.visible)
                  || hbar === null || !hbar.visible))
              return
            probe.kv("renameFieldShown", rowRenames.some(field => field.visible))
            fm._cancelRename()
            probe.kv("renameFieldHidden", !rowRenames.some(field => field.visible))
            probe.kv("horizontalScrollbar", hbar !== null && hbar.visible)
            probe.kv("horizontalScrollbarResting", hbar !== null && hbar.opacity < 0.01)
            const sidebarResizer = probe.findNamed(content, "fileManagerSidebarResizer")
            probe.kv("sidebarResizerHitTarget", sidebarResizer !== null
              && sidebarResizer.width >= 10 && sidebarResizer.z >= 10)
            probe.kv("sidebarResizerHasNoThickRail", sidebarResizer !== null
              && sidebarResizer.color.a === 0)
            const sidebarScrollArea = probe.findNamed(content,
              "fileManagerSidebarScrollArea")
            probe.kv("sidebarScrollAreaFound", sidebarScrollArea !== null)
            probe.kv("sidebarScrollAreaSameParent", sidebarScrollArea !== null
              && sidebarResizer !== null
              && sidebarScrollArea.parent === sidebarResizer.parent)
            probe.kv("sidebarScrollAreaZ", sidebarScrollArea !== null
              ? sidebarScrollArea.z : -1)
            probe.kv("sidebarScrollbarAboveResizer", sidebarScrollArea !== null
              && sidebarResizer !== null
              && sidebarScrollArea.parent === sidebarResizer.parent
              && sidebarScrollArea.z > sidebarResizer.z)
            const priorSidebarWidth = fm.sidebarWidth
            const priorSidebarPref = fm.prefs.sidebarWidth
            fm._resizeStartWidth = 202
            fm._resizeSceneX = 100
            fm._resizeSidebar(232)
            probe.kv("sidebarResizeApplied", fm.sidebarWidth === 232)
            fm._commitSidebarWidth()
            probe.kv("sidebarResizePersisted", Number(fm.prefs.sidebarWidth) === 232)
            fm.sidebarWidth = priorSidebarWidth
            FileManagerApp.setPref("sidebarWidth", priorSidebarPref)
            const previewResizer = probe.findNamed(content, "fileManagerPreviewResizer")
            probe.kv("previewResizerHitTarget", previewResizer !== null
              && previewResizer.width >= 10 && previewResizer.z >= 10)
            probe.kv("previewResizerHasNoThickRail", previewResizer !== null
              && previewResizer.color.a === 0)
            const priorPreviewWidth = fm.previewWidth
            const priorPreviewPref = fm.prefs.previewWidth
            fm._previewResizeStartWidth = 300
            fm._previewResizeSceneX = 100
            fm._resizePreview(140)
            probe.kv("previewResizeApplied", Math.round(fm.previewWidth) === 260)
            fm._commitPreviewWidth()
            probe.kv("previewResizePersisted", Number(fm.prefs.previewWidth) === 260)
            fm.previewWidth = priorPreviewWidth
            FileManagerApp.setPref("previewWidth", priorPreviewPref)
            const vbar = probe.findNamed(content, "fileManagerVerticalScroll")
            probe.kv("verticalScrollbarResting", vbar !== null
              && vbar.restingOpacity > 0.2)
            const header = probe.findNamed(content, "fileManagerDetailsHeader")
            if (view !== null)
              view.contentX = Math.min(24, Math.max(0, view.contentWidth - view.width))
            probe.kv("horizontalHeaderTracks", header !== null
              && view !== null
              && Math.abs(header.x - (fm.leftMargin - view.contentX)) < 0.5)
            const nameHeader = probe.findNamed(content, "fileManagerNameHeader")
            probe.kv("nameHeaderResizable",
              nameHeader !== null && nameHeader.resizable === true)
            if (view !== null) view.contentX = 0

            // Alt+arrows are history even while the icon view owns plain
            // Left/Right for selection movement.
            const historyDir = fm.dir
            FileManagerApp.setPref("view", "icons")
            fm._back = ["/tmp/alt-back"]
            fm._forward = []
            fm.dir = "/tmp/alt-current"
            fm._keyPressed({ key: Qt.Key_Left, modifiers: Qt.AltModifier,
              accepted: false })
            probe.kv("altLeftGoesBack", fm.dir === "/tmp/alt-back")
            fm.dir = "/tmp/alt-current"
            fm._back = []
            fm._forward = ["/tmp/alt-forward"]
            fm._keyPressed({ key: Qt.Key_Right, modifiers: Qt.AltModifier,
              accepted: false })
            probe.kv("altRightGoesForward", fm.dir === "/tmp/alt-forward")
            fm.dir = historyDir
            fm._back = []
            fm._forward = []

            fm.sizeColumnWidth = probe.originalSizeWidth
            FileManagerApp.setPref("columns", probe.originalColumns)
            FileManagerApp.setPref("view", "icons")
            const restricted = { name: "root-only", path: "/tmp/root-only",
              isDir: true, uid: 0, readable: false, executable: false,
              modified: 1, hidden: false, kind: "folder", typeLabel: "Folder" }
            const readableRoot = { name: "usr", path: "/tmp/usr",
              isDir: true, uid: 0, readable: true, executable: true,
              modified: 1, hidden: false, kind: "folder", typeLabel: "Folder" }
            fm.baseEntries = [restricted, readableRoot,
              { name: "preview.png", path: "/tmp/preview.png",
                isDir: false, size: 1024, modified: 1, hidden: false, kind: "image",
                typeLabel: "PNG" }]
            fm._rebuild()
            probe.kv("restrictedFolderDetected", fm._restrictedFolder(restricted))
            probe.kv("readableRootFolderNormal", !fm._restrictedFolder(readableRoot))
            const beforeDeniedDir = fm.dir
            fm._activateRow(restricted)
            fm._openRowMenu(restricted, { x: 8, y: 8 })
            // Availability reaches the consolidated children too.
            const disabledEntry = (list, payload) => list.some(entry =>
              entry.payload === payload && entry.enabled === false)
              || list.some(entry => entry.cascade
                && disabledEntry(entry.cascade, payload))
            probe.kv("restrictedMenuOpsDisabled",
              ["open", "openNewTab", "openSplit", "terminal"].every(payload =>
                disabledEntry(fm._menuEntries, payload)))
            fm._closeMenus()
            probe.kv("permissionDeniedNotice", fm.notice === "Permission denied"
              && fm.dir === beforeDeniedDir)
            fm._showNotice("", false)
            probe.phase = 7
            probe.tick = 0
            return
          }
        }
        if (probe.phase === 7) {
          probe.tick++
          const fm = probe.fm
          const content = fm.window?.contentItem
          const art = probe.findNamed(content, "fileManagerGridArt")
          const body = probe.findNamed(content, "fileManagerGridCellBody")
          if ((art === null || body === null) && probe.tick < 30) return
          const artTop = art !== null && body !== null
            ? art.mapToItem(body, 0, 0).y : -1
          probe.kv("gridArtTopInset", artTop >= 4)
          probe.kv("gridCellTaller", fm.cellHeight >= 124)
          const gridLabel = probe.findNamed(content, "fileManagerGridLabel")
          const gridSlots = probe.findAllNamed(content, "fileManagerGridLabelSlot")
          probe.kv("gridLabelsThreeLines", gridLabel !== null
            && gridLabel.maximumLineCount === 3
            && gridLabel.wrapMode === Text.WrapAtWordBoundaryOrAnywhere
            && gridLabel.elide === Text.ElideRight)
          probe.kv("gridLabelSlotsUniform", gridLabel !== null && gridSlots.length > 0
            && gridSlots.every(slot => Math.abs(slot.height - gridSlots[0].height) < 0.01
              && slot.height >= Math.ceil(gridLabel.font.pixelSize * 1.35) * 3 - 1))
          const gridIcon = probe.findNamed(content, "fileManagerGridIcon")
          probe.kv("gridIconSlightlyLarger", gridIcon !== null && art !== null
            && gridIcon.width >= art.width * 0.56
            && gridIcon.width <= art.width * 0.62)
          const bodies = probe.findAllNamed(content, "fileManagerGridCellBody")
          const restrictedBody = bodies.find(candidate => candidate.parent !== null
            && candidate.parent.entry !== undefined
            && candidate.parent.entry.name === "root-only")
          const arts = probe.findAllNamed(content, "fileManagerGridArt")
          const restrictedArt = arts.find(candidate => candidate.parent !== null
            && candidate.parent.parent !== null
            && candidate.parent.parent.parent !== null
            && candidate.parent.parent.parent.entry !== undefined
            && candidate.parent.parent.parent.entry.name === "root-only")
          probe.kv("gridRestrictedTint", restrictedBody !== undefined
            && restrictedArt !== undefined
            && String(restrictedBody.color) !== String(Ui.tint("red", 0.12))
            && String(restrictedBody.color) !== String(Ui.tint("red", 0.18))
            && String(restrictedArt.color)
              === String(Ui.mix("background_2", "red", 0.3)))
          FileManagerApp.setPref("view", probe.originalView)
          FileManagerApp.setPref("columnVisible", probe.originalColumnVisible)
          probe.phase = 8
          probe.tick = 0
          return
        }
        if (probe.phase === 8) {
          probe.tick++
          const fm = probe.fm
          const content = fm.window?.contentItem
          const sidebar = probe.findNamed(content, "fileManagerSidebar")
          const preview = probe.findNamed(content, "fileManagerPreview")
          // Boot painted the stored widths with the Behaviors off. Once that
          // frame is swapped a toggle must slide instead of snapping, so each
          // panel is sampled mid-animation and has to land somewhere between
          // closed and open.
          if (probe.tick === 1) {
            probe.kv("paneMotionReadyAfterBoot", fm._paneMotionReady === true)
            probe.sidebarCloseSamples = []
            FileManagerApp.setPref("sidebarOpen", false)
            return
          }
          if (probe.tick >= 2 && probe.tick <= 9 && sidebar !== null)
            probe.sidebarCloseSamples.push(sidebar.mapToItem(sidebar.parent, sidebar.width, 0).x)
          if (probe.tick === 9) {
            probe.kv("sidebarCloseAnimated", probe.sidebarCloseSamples.some(width =>
              width > 0.5 && width < fm.sidebarWidth - 0.5))
            probe.kv("sidebarCloseLanded", sidebar !== null && !sidebar.visible
              && fm.sidebarLayoutWidth < 0.5)
            probe.sidebarOpenSamples = []
            FileManagerApp.setPref("sidebarOpen", true)
            return
          }
          if (probe.tick >= 10 && probe.tick <= 17 && sidebar !== null)
            probe.sidebarOpenSamples.push(sidebar.mapToItem(sidebar.parent, sidebar.width, 0).x)
          if (probe.tick === 17) {
            probe.kv("sidebarOpenAnimated", probe.sidebarOpenSamples.some(width =>
              width > 0.5 && width < fm.sidebarWidth - 0.5))
            probe.kv("sidebarOpenFrames", probe.sidebarOpenSamples.join(","))
            probe.kv("sidebarOpenGeometry", [fm.sidebarWidth,
              fm.compactLayout, fm._paneMotionReady])
            probe.kv("sidebarOpenLanded", sidebar !== null && sidebar.visible
              && Math.abs(sidebar.mapToItem(sidebar.parent, sidebar.width, 0).x
                - fm.sidebarWidth) < 0.5)
            probe.previewCloseSamples = []
            FileManagerApp.setPref("preview", false)
            return
          }
          if (probe.tick >= 18 && probe.tick <= 25 && preview !== null)
            probe.previewCloseSamples.push(preview.width)
          if (probe.tick === 25) {
            probe.kv("previewCloseAnimated", probe.previewCloseSamples.some(width =>
              width > 0.5 && width < fm.previewWidth - 0.5))
            FileManagerApp.setPref("preview", true)
            probe.phase = 9
            probe.tick = 0
          }
        }
        if (probe.phase === 9) {
          probe.tick++
          const fm = probe.fm
          const content = fm.window?.contentItem
          const grid = probe.findNamed(content, "fileManagerGrid")
          // Zooming leaves the live grid delegates on the old row pitch while
          // the scroll range takes the new one. Scrolling to an edge then
          // paints a blank band over cells that are still clickable.
          if (probe.tick === 1) {
            FileManagerApp.setPref("sidebarOpen", false)
            FileManagerApp.setPref("preview", false)
            FileManagerApp.setPref("view", "icons")
            FileManagerApp.setPref("zoom", 0)
            const rows = []
            for (let i = 0; i < 200; i++) {
              rows.push({ name: "grid-" + i + ".txt",
                path: "/tmp/grid-overflow/grid-" + i + ".txt", isDir: false,
                size: 10, modified: 1, hidden: false, kind: "text",
                typeLabel: "Text" })
            }
            fm.baseEntries = rows
            fm._rebuild()
            return
          }
          if (probe.tick === 4) { grid.contentY = 1e6; return }
          if (probe.tick === 6) {
            probe.kv("gridBootEndGaps", probe.viewportGaps(grid) || "none")
            probe.gridScrollY = grid.contentY
            FileManagerApp.setPref("zoom", 6)
            return
          }
          if (probe.tick === 9) {
            probe.kv("gridZoomKeepsRow", grid.contentY > 0
              && Math.abs(grid.contentY - probe.gridScrollY) < 8)
            grid.contentY = 1e6
            return
          }
          if (probe.tick === 11) {
            probe.kv("gridZoomEndGaps", probe.viewportGaps(grid) || "none")
            probe.kv("gridZoomEndScrollable", grid.contentHeight > grid.height)
            FileManagerApp.setPref("view", probe.originalView)
            FileManagerApp.setPref("zoom", 0)
            FileManagerApp.setPref("sidebarOpen", true)
            FileManagerApp.setPref("preview", true)
            stateTimer.stop()
            console.log("##DONE##")
          }
        }
      } catch (e) {
        probe.fail("phase " + probe.phase, e)
        stateTimer.stop()
        console.log("##DONE##")
      }
    }
  }
}
