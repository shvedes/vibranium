// Probe: the shared File Picker window against the real native backend.
// Open listing + validated accept, save probing + overwrite confirmation,
// folder mode, portal record queueing, new-folder creation, the removed
// Tree preference, and filesystem edge cases (special names, broken
// symlink, a file deleted under the selection, an unreadable folder).
// The suite creates the fixture tree and points VB_PICKER_DIR at it.
import QtQuick
import Quickshell
import qs.features.pickers.filePicker
import qs.common
import Vibranium.Common.Ui 1.0

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string fixture: String(Quickshell.env("VB_PICKER_DIR") ?? "")
  property var win: null
  property var winHost: null
  property int phase: 0
  property int ticks: 0
  property var acceptedPaths: null
  property bool dismissedSeen: false
  property bool victimDeleted: false
  property bool victimDeleteOk: false
  property int rapidCycles: 0
  property int parityStep: 0
  property int cancelStep: 0
  property int cancelTicks: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function done() {
    console.log("##DONE##")
    stateTimer.stop()
  }

  function settled() {
    return probe.win !== null && !probe.win.loading && probe.win._streamRows === null
      && FilePicker.current !== null
  }

  function rowNamed(name) {
    const win = probe.win
    for (let i = 0; i < win.rows.length; i++) {
      if (win.rows[i].name === name) return i
    }
    return -1
  }

  function findNamed(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findNamed(kids[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function ctrlKey(key) {
    return { key: key, modifiers: Qt.ControlModifier, accepted: false }
  }

  function findText(item, text) {
    if (item === null || item === undefined) return null
    if (item.text === text && item.visible) return item
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findText(kids[i], text)
      if (hit !== null) return hit
    }
    return null
  }

  Component {
    id: winComp
    FilePickerHost {}
  }

  Connections {
    target: FilePicker
    function onAccepted(id, paths) { probe.acceptedPaths = paths }
    function onDismissed(id) { probe.dismissedSeen = true }
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    try {
      probe.winHost = winComp.createObject(probe, {})
      probe.kv("constructed", probe.winHost !== null)
      probe.kv("treePrefRejected", FilePicker.setPref("tree", true) === false)
      const normalized = FilePicker._normalizePrefs({ tree: true, view: "tree" })
      probe.kv("treeViewFallback", normalized.view)
      probe.kv("treeKeyGone", normalized.tree === undefined)
      const id = FilePicker.ask({
        mode: "open", multiple: true, path: probe.fixture, title: "Probe pick"
      }, "probe")
      probe.kv("askId", id > 0)
      probe.kv("secondAskRefused", FilePicker.ask({}, "probe") === 0)
    } catch (e) {
      probe.kv("probe.error", "construct: " + e)
      probe.done()
      return
    }
    stateTimer.start()
  }

  Timer {
    id: stateTimer
    interval: 100
    repeat: true
    running: false

    onTriggered: {
      // The surface unloads its content on close: always re-read the
      // live tree instead of caching a destroyed instance.
      try {
        probe.win = probe.winHost !== null ? (probe.winHost.pickerWindow ?? null) : null
      } catch (e) {
        probe.win = null
      }
      const win = probe.win
      try {
        if (++probe.ticks > 900) {
          probe.kv("probe.error", "timeout in phase " + probe.phase)
          probe.done()
          return
        }
        switch (probe.phase) {
        case 0:
          if (!probe.settled()) return
          probe.kv("dir", win.dir)
          const names = win.rows.map(function(r) { return r.name })
          probe.kv("names", names.join(","))
          probe.kv("nonUtf8Listed", probe.rowNamed("bad\ufffdname.txt") >= 0)
          probe.kv("specialListed", probe.rowNamed("sp ace%.txt") >= 0
            && probe.rowNamed("ümläut.txt") >= 0)
          probe.kv("brokenListed", probe.rowNamed("broken.txt") >= 0)
          const at = probe.rowNamed("a.txt")
          probe.kv("foundText", at >= 0)
          win._selectIndex(at, 0, true)
          probe.kv("selected", win.selectedPath)
          win._acceptSelection()
          probe.phase = 1
          return
        case 1:
          if (probe.acceptedPaths === null || FilePicker.current !== null) return
          probe.kv("accepted", probe.acceptedPaths.join(","))
          probe.kv("closedAfterAccept", FilePicker.current === null)
          probe.acceptedPaths = null
          FilePicker.ask({ mode: "save", path: probe.fixture, name: "new.txt" }, "probe")
          probe.phase = 2
          return
        case 2:
          if (!probe.settled()) return
          probe.kv("saveMode", win.saveMode)
          probe.kv("savePathText", win.pathText)
          if (!win._targetProbed) return
          probe.kv("saveTargetAbsent", win.targetExists === false)
          win._acceptTarget(win.pathText)
          probe.phase = 3
          return
        case 3:
          if (probe.acceptedPaths === null || FilePicker.current !== null) return
          probe.kv("saveAccepted", probe.acceptedPaths.join(","))
          probe.acceptedPaths = null
          FilePicker.ask({ mode: "folder", path: probe.fixture }, "probe")
          probe.phase = 4
          return
        case 4:
          if (!probe.settled()) return
          win._acceptSelection()
          probe.phase = 5
          return
        case 5:
          if (probe.acceptedPaths === null || FilePicker.current !== null) return
          probe.kv("folderAccepted", probe.acceptedPaths.join(","))
          probe.acceptedPaths = null
          FilePicker._portalLine(JSON.stringify({
            type: "request", id: 77, method: "OpenFile", appId: "org.example.Probe",
            parentWindow: "xdg-desktop-portal", title: "Portal pick",
            acceptLabel: "_Open", modal: true, multiple: false, directory: false,
            currentFolder: probe.fixture, currentName: "",
            filters: [{ name: "Text", patterns: [{ type: 0, pattern: "*.txt" }] }],
            currentFilterIndex: 0, choices: [], files: []
          }))
          FilePicker._portalLine(JSON.stringify({
            type: "request", id: 78, method: "SaveFile", appId: "org.example.Probe",
            parentWindow: "", title: "Portal save", acceptLabel: "_Save",
            modal: true, currentFolder: probe.fixture, currentName: "portal.txt",
            filters: [], currentFilterIndex: -1, choices: [], files: []
          }))
          probe.kv("portalQueued", FilePicker._portalQueue.length)
          probe.phase = 6
          return
        case 6:
          if (FilePicker.current === null || FilePicker.current.source !== "portal") return
          probe.kv("portalMode", FilePicker.current.mode)
          probe.kv("portalFilterName", FilePicker.current.portalFilters[0].name)
          probe.kv("portalTitle", FilePicker.current.title)
          probe.kv("portalDirRight", win.dir === probe.fixture)
          FilePicker.dismiss()
          probe.phase = 7
          return
        case 7:
          if (FilePicker.current === null || FilePicker.current.source !== "portal") return
          probe.kv("portalNextMode", FilePicker.current.mode)
          probe.kv("portalNextName", FilePicker.current.name)
          probe.kv("queueDrained", FilePicker._portalQueue.length === 0)
          FilePicker.dismiss()
          probe.phase = 8
          return
        case 8:
          if (FilePicker.current !== null) return
          FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
          probe.phase = 9
          return
        case 9:
          if (!probe.settled()) return
          win.newFolderName = "made-by-probe"
          win._createFolder()
          probe.phase = 10
          return
        case 10:
          if (win.dir !== probe.fixture + "/made-by-probe") return
          probe.kv("newFolderDir", win.dir)
          FilePicker.dismiss()
          probe.phase = 11
          return
        case 11:
          if (FilePicker.current !== null) return
          FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
          probe.phase = 12
          return
        case 12: {
          // Broken symlink: listed, selectable, and accepted as a path
          // (its target is the caller's problem, existence is lstat-true).
          if (!probe.settled()) return
          const at = probe.rowNamed("broken.txt")
          probe.kv("brokenSelectable", at >= 0)
          win._selectIndex(at, 0, true)
          win._acceptSelection()
          probe.phase = 13
          return
        }
        case 13:
          if (probe.acceptedPaths === null || FilePicker.current !== null) return
          probe.kv("brokenAccepted", probe.acceptedPaths.join(","))
          probe.acceptedPaths = null
          FilePicker.ask({ mode: "save", path: probe.fixture, name: "a.txt" }, "probe")
          probe.phase = 14
          return
        case 14:
          // Overwrite needs the second press.
          if (!probe.settled() || !win._targetProbed) return
          probe.kv("overwriteTargetExists", win.targetExists === true)
          win._acceptTarget(win.pathText)
          probe.kv("overwriteArmed", win.replaceConfirmed === true
            && FilePicker.current !== null)
          win._acceptTarget(win.pathText)
          probe.phase = 15
          return
        case 15:
          if (probe.acceptedPaths === null || FilePicker.current !== null) return
          probe.kv("overwriteAccepted", probe.acceptedPaths.join(","))
          probe.acceptedPaths = null
          FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
          probe.phase = 16
          return
        case 16: {
          // A file deleted under the selection must fail validation and
          // keep the dialog open, never settle with the stale path.
          if (!probe.settled()) return
          if (!probe.victimDeleted) {
            const at = probe.rowNamed("victim.txt")
            win._selectIndex(at, 0, true)
            const victim = probe.fixture + "/victim.txt"
            win._backend.request("delete", { paths: [victim] },
              function() { probe.victimDeleted = true; probe.victimDeleteOk = true },
              function() { probe.victimDeleted = true; probe.victimDeleteOk = false })
            return
          }
          win._acceptSelection()
          probe.phase = 17
          return
        }
        case 17:
          // Two distinct behaviours, recorded under distinct keys so
          // neither can mask the other:
          // - the delete itself succeeded: the still-open dialog with
          // the "selection changed" notice is the validated
          // rejection (victimAccepted=false), and an accept of the
          // deleted path would be a genuine defect;
          // - the delete request failed/refused: the file still
          // exists, so accepting it is the legitimate existing-path
          // behaviour (victimAcceptedAfterDeleteFailure), not a race.
          probe.kv("victimDeleteOk", probe.victimDeleteOk)
          if (probe.acceptedPaths !== null) {
            probe.kv("victimStillOpen", false)
            if (probe.victimDeleteOk) {
              probe.kv("victimAccepted", true)
            } else {
              probe.kv("victimAcceptedAfterDeleteFailure", true)
            }
            probe.kv("victimNotice", false)
            probe.acceptedPaths = null
            probe.phase = 18
            return
          }
          if (!probe.settled()) return
          probe.kv("victimStillOpen", FilePicker.current !== null)
          probe.kv("victimAccepted", false)
          probe.kv("victimNotice", String(win.notice).includes("changed"))
          FilePicker.dismiss()
          probe.phase = 18
          return
        case 18:
          if (FilePicker.current !== null) return
          FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
          probe.phase = 19
          return
        case 19:
          if (!probe.settled()) return
          win._navigate(probe.fixture + "/noaccess", true)
          probe.phase = 20
          return
        case 20:
          // The motion fade defers _commitNavigate. Reading while the
          // pending path is still set observes the previous folder, not
          // the navigation under test.
          if (win._pendingNavPath !== "" || win.loading || win._streamRows !== null) return
          probe.kv("noaccessErrorShown", win.loadError !== "")
          probe.kv("noaccessDirKept", win.dir === probe.fixture + "/noaccess")
          win._navigate(probe.fixture, true)
          probe.phase = 21
          return
        case 21: {
          if (!probe.settled() || win.dir !== probe.fixture) return
          // Empty-space menu carries folder creation (toolbar button is
          // gone); firing its payload opens the shared dialog.
          win._openEmptyMenu({ x: 10, y: 10 })
          let mkdirEntry = null
          for (let i = 0; i < win._menuEntries.length; i++) {
            if (win._menuEntries[i].payload === "mkdir") mkdirEntry = win._menuEntries[i]
          }
          probe.kv("emptyMenuHasMkdir", mkdirEntry !== null
            && mkdirEntry.label === "Create New Folder")
          win._closeMenus()
          win._menuActivated({ payload: "mkdir" })
          probe.kv("mkdirViaMenuOpens", win.newFolderOpen === true)
          win.newFolderOpen = false
          // Devices: every backend volume is listed, mounted or not, with
          // a usage ratio for mounted ones.
          probe.kv("devicesListed", win._devicesBackend.length)
          probe.kv("fixedDevicesListed", win.fixedDevices.length)
          let systemUsage = -1
          for (let i = 0; i < win.fixedDevices.length; i++) {
            if (win.fixedDevices[i].system === true)
              systemUsage = win._deviceUsageRatio(win.fixedDevices[i])
          }
          probe.kv("systemUsageRatio", systemUsage)
          // Row menu carries copy-path and properties beside bookmarks.
          const at = probe.rowNamed("a.txt")
          win._openFolderMenu(win.rows[at], { x: 10, y: 10 })
          const payloads = win._menuEntries.map(function(e) { return String(e.payload ?? "") })
          probe.kv("rowMenuPayloads", payloads.join(","))
          win._closeMenus()
          win._menuActivated({ payload: "copyPath" })
          probe.kv("copyPathKeepsSelection", win.selectedPaths.length > 0)
          FilePicker.dismiss()
          probe.phase = 22
          return
        }
        case 22:
          // Rapid open/close cycling: backend stop/start churn must not
          // strand a later visit (generation fencing under churn).
          if (probe.rapidCycles < 5) {
            if (FilePicker.current !== null) {
              FilePicker.dismiss()
            } else {
              probe.rapidCycles++
              FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
            }
            return
          }
          probe.kv("rapidCyclesDone", probe.rapidCycles)
          if (FilePicker.current !== null) FilePicker.dismiss()
          probe.phase = 23
          return
        case 23:
          if (FilePicker.current !== null) return
          FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
          probe.phase = 24
          return
        case 24:
          if (!probe.settled()) return
          probe.kv("afterRapidRows", win.rows.length)
          FilePicker.dismiss()
          probe.phase = 25
          return
        case 25: {
          if (FilePicker.current !== null) return
          const line = JSON.stringify({
            type: "request", id: 88, method: "OpenFile", appId: "org.example.Probe",
            parentWindow: "", title: "Reconnect", acceptLabel: "_Open",
            modal: true, multiple: false, directory: false,
            currentFolder: probe.fixture, currentName: "",
            filters: [], currentFilterIndex: -1, choices: [], files: []
          })
          FilePicker._portalLine(line)
          probe.kv("reconnectPresented", FilePicker.current !== null
            && FilePicker.current.portalId === 88)
          // Duplicate delivery of the same backend request is a no-op.
          FilePicker._portalLine(line)
          probe.kv("reconnectDeduped", FilePicker.current !== null
            && FilePicker.current.portalId === 88 && FilePicker._portalQueue.length === 0)
          // A sync naming a different presented id retires the visit.
          FilePicker._portalLine(JSON.stringify({ type: "sync", presented: 0 }))
          probe.kv("syncRetiresStale", FilePicker.current === null)
          probe.phase = 26
          return
        }
        case 26: {
          // View parity: Ctrl+1/2/3 drive the same _setView action the
          // toolbar cycle uses; the columns menu opens at its invocation
          // point; the filter menu fits its widest entry and never
          // narrows below its button.
          if (FilePicker.current === null) {
            FilePicker.ask({
              mode: "open", path: probe.fixture,
              filters: [
                { name: "All files with a very long descriptive filter name", globs: ["*.txt"] },
                { name: "Text documents", globs: ["*.md"] }
              ]
            }, "probe")
            return
          }
          if (!probe.settled()) return
          const content = win.window.contentItem
          switch (probe.parityStep) {
          case 0: {
            const ev = probe.ctrlKey(Qt.Key_2)
            win._keyPressed(ev)
            probe.kv("ctrl2Accepted", ev.accepted === true)
            probe.kv("ctrl2Pending", win._pendingView)
            probe.parityStep = 1
            return
          }
          case 1:
            if (win.prefs.view !== "list") return
            probe.kv("ctrl2List", true)
            probe.parityStep = 21
            return
          case 21: {
            // List column-flow geometry: flow order, hit-testing,
            // keyboard steps and rubber-band selection over the flow.
            const grid = probe.findNamed(content, "filePickerListGrid")
            const band = probe.findNamed(content, "filePickerRubberBand")
            if (grid === null || band === null) return
            const item0 = grid.itemAtIndex(0)
            const item2 = grid.itemAtIndex(2)
            if (item0 === null || item2 === null) return
            probe.kv("listColumnWidthRange", win.listColumnWidth >= 190
              && win.listColumnWidth <= 440)
            probe.kv("listFlowOrder", item2.y > item0.y || item2.x > item0.x)
            probe.kv("listRowsPerColumnPositive", win._listRowsPerColumn() >= 1)
            const p2 = item2.mapToItem(band, item2.width / 2, item2.height / 2)
            probe.kv("listRowIndexAtCenter", win._rowIndexAt(p2.x, p2.y) === 2)
            win._selectIndex(1, 0, true)
            win._step(1)
            probe.kv("listStepDown", win.selectedPath === win.rows[2].path)
            win._selectIndex(0, 0, true)
            win._horizontalStep(1)
            const expectRight = win.rows[Math.min(win.rows.length - 1,
              win._listRowsPerColumn())].path
            probe.kv("listStepRight", win.selectedPath === expectRight)
            const p0 = item0.mapToItem(band, item0.width / 2, item0.height / 2)
            win._rubberBegin(p0.x, p0.y)
            win._rubberMove(p2.x, p2.y)
            probe.kv("listRubberSelects", win.selectedPaths.length >= 3
              && win.selectedPaths[0] === win.rows[0].path
              && win.selectedPaths[1] === win.rows[1].path
              && win.selectedPaths[2] === win.rows[2].path)
            win._rubberEnd()
            win._keyPressed(probe.ctrlKey(Qt.Key_3))
            probe.parityStep = 2
            return
          }
          case 2:
            if (win.prefs.view !== "details") return
            probe.kv("ctrl3Details", true)
            win._keyPressed(probe.ctrlKey(Qt.Key_1))
            probe.parityStep = 3
            return
          case 3:
            if (win.prefs.view !== "icons") return
            probe.kv("ctrl1Icons", true)
            // The toolbar cycle reaches the same pending-view action.
            win._cycleView(1)
            probe.kv("toolbarCyclePending", win._pendingView)
            probe.parityStep = 4
            return
          case 4:
            if (win.prefs.view !== "list") return
            win._cycleView(1)
            probe.parityStep = 5
            return
          case 5: {
            if (win.prefs.view !== "details") return
            const sizeHeader = probe.findText(content, "Size")
            probe.kv("sizeHeaderShown", sizeHeader !== null && sizeHeader.width > 0)
            win._openColumnsMenu({ x: 320, y: 210 })
            probe.parityStep = 6
            return
          }
          case 6: {
            const menu = probe.findNamed(content, "filePickerFolderMenu")
            probe.kv("columnsMenuFound", menu !== null)
            probe.kv("columnsMenuAtPoint", menu !== null
              && Math.abs(menu.x - 320) < 1.5 && Math.abs(menu.y - 210) < 1.5)
            probe.kv("columnsMenuNotTopLeft", menu !== null
              && !(menu.x <= menu.edge && menu.y <= menu.edge))
            if (menu !== null) menu.close()
            win._openColumnsMenu({ x: 100000, y: 100000 })
            probe.parityStep = 7
            return
          }
          case 7: {
            const menu = probe.findNamed(content, "filePickerFolderMenu")
            probe.kv("columnsMenuClampedInside", menu !== null
              && menu.x >= menu.edge && menu.y >= menu.edge
              && menu.x + menu.width <= menu.boundWidth - menu.edge + 0.5
              && menu.y + menu.height <= menu.boundHeight - menu.edge + 0.5)
            if (menu !== null) menu.close()
            probe.parityStep = 8
            return
          }
          case 8:
            probe.parityStep = 9
            return
          case 9: {
            if (!probe.settled() || win.filters.length < 2) return
            const field = probe.findNamed(content, "filePickerFilterField")
            const label = probe.findNamed(content, "filePickerFilterLabel")
            probe.kv("filterFieldFound", field !== null)
            probe.kv("filterButtonFullName", label !== null && label.truncated === false)
            probe.kv("filterButtonFitsLabel", field !== null && label !== null
              && field.width >= label.implicitWidth + 40)
            const menu = probe.findNamed(content, "filePickerFilterMenu")
            const tip = probe.findNamed(content, "filePickerFilterTip")
            if (field !== null && menu !== null) {
              menu.entries = [
                { label: "All files with a very long descriptive filter name", indicator: "radio", checked: true, payload: 0 },
                { label: "Text documents", indicator: "radio", checked: false, payload: 1 }
              ]
              menu.minWidth = field.width
              const at = field.mapToItem(content, 0, 0)
              menu.openFor({ x: at.x, y: at.y, width: field.width, height: field.height })
            }
            probe.parityStep = 10
            return
          }
          case 10: {
            const menu = probe.findNamed(content, "filePickerFilterMenu")
            const field = probe.findNamed(content, "filePickerFilterField")
            const tip = probe.findNamed(content, "filePickerFilterTip")
            probe.kv("filterMenuAtLeastButton", menu !== null && field !== null
              && menu.width >= field.width - 0.5)
            probe.kv("filterMenuFitsWidest", menu !== null
              && menu.width >= menu.contentWidth + 2 * menu.padding - 0.5)
            probe.kv("filterMenuNotLeftPinned", menu !== null && menu.x > 50)
            probe.kv("filterTipSuppressed", tip !== null && tip.suppressed === true)
            if (menu !== null) menu.close()
            win._setView("icons")
            probe.parityStep = 11
            return
          }
          case 11:
            if (win.prefs.view !== "icons") return
            probe.parityStep = 12
            return
          case 12: {
            // Offscreen rendered-geometry evidence for Icons parity: the
            // shared art tile paints the solid tile ground behind the
            // glyph (the File Manager's background_2), at the shared
            // art size for this zoom.
            const art = probe.findNamed(content, "filePickerGridArt")
            probe.kv("gridArtFound", art !== null)
            probe.kv("gridArtTileGround", art !== null
              && String(art.color) === String(Ui.solid("background_2")))
            probe.kv("gridArtSize", art !== null ? art.width : -1)
            FilePicker.dismiss()
            probe.phase = 27
            probe.cancelStep = 0
            probe.cancelTicks = 0
            return
          }
          }
          return
        }
        case 27: {
          // Cancel during load: the surface presents synchronously at
          // acceptance while content attaches later; cancelling before
          // attach must leave no window behind (no resurrection), and a
          // fresh ask afterwards presents and settles normally.
          if (FilePicker.current !== null && probe.cancelStep === 2) {
            if (!probe.settled()) return
            probe.kv("reaskAfterCancelSettles", win !== null && win.rows.length > 0)
            // Single-filter request: the hidden filter button owns no
            // footer space, so the path field spans up to its normal
            // margin from the Cancel button (no dead gap).
            const content27 = win.window.contentItem
            const pathField = probe.findNamed(content27, "filePickerPathField")
            const filterField = probe.findNamed(content27, "filePickerFilterField")
            const cancelButton = probe.findNamed(content27, "filePickerCancelButton")
            probe.kv("pathFieldFound", pathField !== null && cancelButton !== null)
            probe.kv("pathFieldSpansToCancel", pathField !== null && filterField !== null
              && cancelButton !== null && !filterField.visible && filterField.width === 0
              && Math.abs((pathField.x + pathField.width)
                - (cancelButton.x - pathField.anchors.rightMargin)) < 1.0)
            FilePicker.dismiss()
            probe.done()
            return
          }
          switch (probe.cancelStep) {
          case 0:
            FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
            probe.kv("surfaceBeforeContent", probe.winHost.surface !== null
              && probe.winHost.pickerWindow === null)
            FilePicker.dismiss()
            probe.cancelStep = 1
            return
          case 1:
            if (FilePicker.current !== null) return
            if (++probe.cancelTicks < 5) return
            probe.kv("cancelDuringLoadNoWindow", probe.winHost.surface === null
              && probe.winHost.pickerWindow === null)
            FilePicker.ask({ mode: "open", path: probe.fixture }, "probe")
            probe.cancelStep = 2
            return
          }
          return
        }
        }
      } catch (e) {
        probe.kv("probe.error", "phase " + probe.phase + ": " + e)
        probe.done()
      }
    }
  }
}
