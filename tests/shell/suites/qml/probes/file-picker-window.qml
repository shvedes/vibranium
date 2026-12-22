// Probe: the standalone portal picker window (staged bundle
// FilePickerWindow.qml) over its real PickerService and the real native
// vb-app-file-manager backend. Port of probes/file-picker.qml +
// file-picker-prefs.qml: listing, validated accept, save probing +
// overwrite confirmation, folder mode, portal record queueing through
// PickerService.present, new-folder creation, filesystem edge cases
// (special names, broken symlink, a file deleted under the selection, an
// unreadable folder), rapid cycling, the stale-dismiss seam, the
// QVariantList-sequence conversion seam (_asArray), filter preselection,
// view parity geometry, and PickerService preference persistence.
//
// Harness shape (see the suite header for the full justification):
// PickerHost.qml cannot run here - it needs the C++ vbPicker context
// property and a VbAppWindow toplevel, neither of which a plain QML
// runner (qs/qml6/host-driver) can inject. FilePickerWindow.qml itself
// never reads vbPicker: it talks only to the injected service (`_svc`).
// So this probe loads the staged FilePickerWindow.qml by file URL and
// drives the window's own direct-instantiation service (win._svc, the
// real staged PickerService with a null bridge): present/finish/
// dismiss/queue/prefs semantics are the production ones, not a stub
// reimplementation. The suite points VB_PICKER_WINDOW_URL at the staged
// artifact copy and VB_PICKER_DIR at the fixture tree; VB_PICKER_PREFS_MODE
// selects the prefs phase ("set"/"check"/"corrupt", empty = main).
import QtQuick
import Quickshell
import qs.common
import Vibranium.Common.Ui 1.0

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string fixture: String(Quickshell.env("VB_PICKER_DIR") ?? "")
  readonly property string prefsDir: String(Quickshell.env("VB_PREFS_DIR") ?? "")
  readonly property string otherDir: String(Quickshell.env("VB_PREFS_OTHER") ?? "")
  readonly property string prefsMode: String(Quickshell.env("VB_PICKER_PREFS_MODE") ?? "")
  readonly property string windowUrl: String(Quickshell.env("VB_PICKER_WINDOW_URL") ?? "")
  property var win: null
  property var svc: null
  property int phase: 0
  property int ticks: 0
  property var acceptedPaths: null
  property int acceptedId: -1
  property int settledResponse: -99
  property int settledPortalId: -1
  property string settledPaths: ""
  property int settledFilterIndex: -99
  property bool dismissedSeen: false
  property bool victimDeleted: false
  property bool victimDeleteOk: false
  property int rapidCycles: 0
  property int parityStep: 0
  property int cancelStep: 0
  property int cancelTicks: 0
  property string snapshot: ""
  property int flushWaits: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function done() {
    console.log("##DONE##")
    stateTimer.stop()
  }

  function settled() {
    return probe.win !== null && probe.svc !== null && !probe.win.loading
      && probe.win._streamRows === null && probe.svc.current !== null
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

  function ctrlKey(key) {
    return { key: key, modifiers: Qt.ControlModifier, accepted: false }
  }

  function joinList(value) {
    if (value === null || value === undefined || typeof value.length !== "number") return ""
    const out = []
    for (let i = 0; i < value.length; i++) out.push(String(value[i] ?? ""))
    return out.join(",")
  }

  // A portal present record in the C++ request-map shape. Overrides
  // replace whole fields (filters/choices/files stay caller-supplied so
  // the sequence-seam phase can pass array-like values verbatim).
  function portalMsg(overrides) {
    const msg = {
      id: 0, method: "OpenFile", appId: "org.example.Probe",
      parentWindow: "", title: "Probe pick", acceptLabel: "_Open",
      modal: true, multiple: false, directory: false,
      currentFolder: probe.fixture, currentName: "",
      filters: [], currentFilterIndex: -1, choices: [], files: []
    }
    return Object.assign(msg, overrides || {})
  }

  function present(overrides) {
    return probe.svc.present(probe.portalMsg(overrides))
  }

  // An indexable non-array sequence, shaped exactly like the QVariantList
  // values that cross from C++ (length + indexed elements, no Array brand).
  function seq(items) {
    const out = { length: items.length }
    for (let i = 0; i < items.length; i++) out[i] = items[i]
    return out
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    try {
      const comp = Qt.createComponent(probe.windowUrl)
      if (comp.status !== Component.Ready) {
        probe.kv("probe.error", "window component: " + comp.errorString())
        probe.done()
        return
      }
      probe.win = comp.createObject(probe, {})
      probe.kv("constructed", probe.win !== null)
      if (probe.win === null) {
        probe.kv("probe.error", "window createObject returned null")
        probe.done()
        return
      }
      probe.svc = probe.win._svc
      probe.svc.accepted.connect(function(id, paths) {
        probe.acceptedPaths = paths
        probe.acceptedId = id
      })
      probe.svc.dismissed.connect(function(id) { probe.dismissedSeen = true })
      probe.svc.settled.connect(function(id, response, uris, pathKeys, choices, filterIndex, writable) {
        probe.settledPortalId = id
        probe.settledResponse = response
        probe.settledPaths = probe.joinList(uris)
        probe.settledFilterIndex = filterIndex
      })
      // The removed Tree view mode is refused by the same setPref /
      // normalization seam the prefs phases below exercise in-process.
      probe.kv("treePrefRejected", probe.svc.setPref("tree", true) === false)
      const normalized = probe.svc._normalizePrefs({ tree: true, view: "tree" })
      probe.kv("treeViewFallback", normalized.view)
      probe.kv("treeKeyGone", normalized.tree === undefined)
    } catch (e) {
      probe.kv("probe.error", "construct: " + e)
      probe.done()
      return
    }
    if (probe.prefsMode === "set") probe.phase = 110
    else if (probe.prefsMode === "corrupt") probe.phase = 120
    else if (probe.prefsMode === "check") probe.phase = 130
    else probe.phase = 100
    stateTimer.start()
  }

  Timer {
    id: stateTimer
    interval: 100
    repeat: true
    running: false

    onTriggered: {
      const win = probe.win
      const svc = probe.svc
      try {
        if (++probe.ticks > 1200) {
          probe.kv("probe.error", "timeout in phase " + probe.phase)
          probe.done()
          return
        }
        switch (probe.phase) {
        // ---------------------------------------------------------- main
        case 100:
          probe.kv("firstPresentReturns", probe.present({
            id: 101, multiple: true, title: "Probe pick"
          }) === true)
          probe.phase = 0
          return
        case 0:
          if (!probe.settled()) return
          probe.kv("dir", win.dir)
          probe.kv("portalTitleArrives", svc.current.title)
          probe.kv("portalModeArrives", svc.current.mode)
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
          probe.kv("footerPathName", win.pathText)
          win._acceptSelection()
          probe.phase = 1
          return
        case 1:
          if (probe.acceptedPaths === null || svc.current !== null) return
          probe.kv("accepted", probe.joinList(probe.acceptedPaths))
          probe.kv("closedAfterAccept", svc.current === null)
          probe.kv("settledResponse", probe.settledResponse)
          probe.kv("settledPortalId", probe.settledPortalId)
          probe.kv("settledPaths", probe.settledPaths)
          probe.acceptedPaths = null
          probe.present({ id: 102, method: "SaveFile", title: "Save pick",
            currentName: "new.txt" })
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
          if (probe.acceptedPaths === null || svc.current !== null) return
          probe.kv("saveAccepted", probe.joinList(probe.acceptedPaths))
          probe.acceptedPaths = null
          probe.present({ id: 103, method: "OpenFile", directory: true,
            title: "Folder pick" })
          probe.phase = 4
          return
        case 4:
          if (!probe.settled()) return
          probe.kv("folderRowsAllDirs", win.rows.length > 0
            && win.rows.every(function(r) { return r.isDir === true }))
          probe.kv("folderMode", win.folderMode)
          win._acceptSelection()
          probe.phase = 5
          return
        case 5:
          if (probe.acceptedPaths === null || svc.current !== null) return
          probe.kv("folderAccepted", probe.joinList(probe.acceptedPaths))
          probe.acceptedPaths = null
          probe.present({
            id: 77, title: "Portal pick", acceptLabel: "_Open",
            filters: [{ name: "Text", patterns: [{ type: 0, pattern: "*.txt" }] }],
            currentFilterIndex: 0
          })
          probe.present({
            id: 78, method: "SaveFile", title: "Portal save", acceptLabel: "_Save",
            currentName: "portal.txt"
          })
          probe.kv("portalQueued", svc._queue.length)
          probe.phase = 6
          return
        case 6:
          if (svc.current === null || svc.current.portalId !== 77) return
          if (!probe.settled()) return
          probe.kv("portalMode", svc.current.mode)
          probe.kv("portalFilterName", svc.current.portalFilters[0].name)
          probe.kv("portalTitle", svc.current.title)
          probe.kv("portalDirRight", win.dir === probe.fixture)
          probe.kv("portalFilterTxtOnly", probe.rowNamed("a.txt") >= 0
            && probe.rowNamed("pic.png") < 0 && probe.rowNamed("b.txt") >= 0)
          probe.kv("portalFilterRows", win.rows.map(function(r) { return r.name }).join(","))
          svc.dismiss()
          probe.phase = 7
          return
        case 7:
          if (svc.current === null || svc.current.portalId !== 78) return
          probe.kv("portalNextMode", svc.current.mode)
          probe.kv("portalNextName", svc.current.name)
          probe.kv("queueDrained", svc._queue.length === 0)
          svc.dismiss()
          probe.phase = 8
          return
        case 8:
          if (svc.current !== null) return
          probe.present({ id: 104, title: "New folder pick" })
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
          svc.dismiss()
          probe.phase = 11
          return
        case 11:
          if (svc.current !== null) return
          probe.present({ id: 105, title: "Broken link pick" })
          probe.phase = 12
          return
        case 12: {
          // Broken symlink: listed, selectable, and accepted as a path
          // (its target is the caller's problem, existence is lstat-true).
          if (!probe.settled()) return
          const atB = probe.rowNamed("broken.txt")
          probe.kv("brokenSelectable", atB >= 0)
          win._selectIndex(atB, 0, true)
          win._acceptSelection()
          probe.phase = 13
          return
        }
        case 13:
          if (probe.acceptedPaths === null || svc.current !== null) return
          probe.kv("brokenAccepted", probe.joinList(probe.acceptedPaths))
          probe.acceptedPaths = null
          probe.present({ id: 106, method: "SaveFile", title: "Overwrite pick",
            currentName: "a.txt" })
          probe.phase = 14
          return
        case 14:
          // Overwrite needs the second press.
          if (!probe.settled() || !win._targetProbed) return
          probe.kv("overwriteTargetExists", win.targetExists === true)
          win._acceptTarget(win.pathText)
          probe.kv("overwriteArmed", win.replaceConfirmed === true
            && svc.current !== null)
          win._acceptTarget(win.pathText)
          probe.phase = 15
          return
        case 15:
          if (probe.acceptedPaths === null || svc.current !== null) return
          probe.kv("overwriteAccepted", probe.joinList(probe.acceptedPaths))
          probe.acceptedPaths = null
          probe.present({ id: 107, title: "Victim pick" })
          probe.phase = 16
          return
        case 16: {
          // A file deleted under the selection must fail validation and
          // keep the dialog open, never settle with the stale path.
          if (!probe.settled()) return
          if (!probe.victimDeleted) {
            const atV = probe.rowNamed("victim.txt")
            win._selectIndex(atV, 0, true)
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
          // neither can mask the other (ported verbatim from the shell
          // probe): delete succeeded -> still-open rejection; delete
          // failed -> accepting the still-existing file is legitimate.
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
          probe.kv("victimStillOpen", svc.current !== null)
          probe.kv("victimAccepted", false)
          probe.kv("victimNotice", String(win.notice).includes("changed"))
          svc.dismiss()
          probe.phase = 18
          return
        case 18:
          if (svc.current !== null) return
          probe.present({ id: 108, title: "Noaccess pick" })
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
          probe.kv("footerBlankWhenNothingSelected", win.pathText === "")
          const pathBar = probe.findNamed(win, "filePickerPathBar")
          const pathPopup = probe.findNamed(win, "filePickerPathPopup")
          probe.kv("pathPopupMatchesField", pathBar !== null && pathPopup !== null
            && String(pathPopup.color) === String(pathBar.color))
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
          probe.kv("placesHaveFileSystem", win.places.some(function(p) {
            return p.path === "/"
          }))
          probe.kv("placesHaveHome", win.places.some(function(p) {
            return p.label === "Home"
          }))
          const networksAction = probe.findNamed(win, "filePickerNetworksAction")
          probe.kv("networksAddAction", networksAction !== null
            && networksAction.text === "Add network drive")
          probe.kv("networksAddTarget",
            probe.findNamed(win, "filePickerNetworksAdd") !== null)
          probe.kv("deviceColumnReorderable",
            probe.findNamed(win, "filePickerFixedDeviceColumn") !== null)
          const deviceRow = probe.findNamed(win, "filePickerDeviceRow")
          probe.kv("deviceRowReorderable", deviceRow !== null
            && deviceRow.reorderable === true)
          const fixedCount = win.fixedDevices.length
          let hideEntryShown = false
          if (fixedCount > 0) {
            const firstDevice = win.fixedDevices[0]
            win._openDeviceMenu(firstDevice, { x: 10, y: 10 })
            hideEntryShown = win._menuEntries.some(function(e) {
              return e.payload === "deviceHide"
            })
            win._closeMenus()
            win._setDeviceHidden(firstDevice, true)
            probe.kv("deviceHideHidesRow", win.fixedDevices.length === fixedCount - 1)
            win._setDeviceHidden(firstDevice, false)
            probe.kv("deviceUnhideRestoresRow", win.fixedDevices.length === fixedCount)
          }
          probe.kv("deviceHideEntry", hideEntryShown)
          win._openDeviceHeaderMenu({ x: 10, y: 10 })
          probe.kv("deviceHeaderHiddenToggle", win._menuEntries.some(function(e) {
            return e.payload === "showHiddenDevices"
          }))
          win._closeMenus()
          let systemUsage = -1
          for (let i = 0; i < win.fixedDevices.length; i++) {
            if (win.fixedDevices[i].system === true)
              systemUsage = win._deviceUsageRatio(win.fixedDevices[i])
          }
          probe.kv("systemUsageRatio", systemUsage)
          // Row menu carries copy-path, delete actions and properties.
          const atM = probe.rowNamed("a.txt")
          win._selectIndex(atM, 0, true)
          win._openFolderMenu(win.rows[atM], { x: 10, y: 10 })
          const payloads = win._menuEntries.map(function(e) { return String(e.payload ?? "") })
          probe.kv("rowMenuPayloads", payloads.join(","))
          win._closeMenus()
          win._menuActivated({ payload: "copyPath" })
          probe.kv("copyPathKeepsSelection", win.selectedPaths.length > 0)

          // Permanent deletes are confirmed; cancel keeps the file.
          const atDel = probe.rowNamed("delete-me.txt")
          probe.kv("deleteFixtureListed", atDel >= 0)
          if (atDel >= 0) {
            win._selectIndex(atDel, 0, true)
            win._openFolderMenu(win.rows[atDel], { x: 10, y: 10 })
            let trashEntry = null
            let deleteEntry = null
            for (let i = 0; i < win._menuEntries.length; i++) {
              if (win._menuEntries[i].payload === "trash") trashEntry = win._menuEntries[i]
              if (win._menuEntries[i].payload === "delete") deleteEntry = win._menuEntries[i]
            }
            probe.kv("rowMenuHasTrash", trashEntry !== null
              && trashEntry.label === "Move to Trash" && trashEntry.enabled === true)
            probe.kv("rowMenuHasDelete", deleteEntry !== null
              && deleteEntry.label === "Delete Permanently" && deleteEntry.enabled === true)
            win._menuActivated({ payload: "delete" })
            probe.kv("deleteDialogOpens", win.deleteOpen === true
              && win._deleteMessage.indexOf("delete-me.txt") >= 0)
            probe.kv("deleteDialogAnimatesIn", win._dialogReveal < 0.999)
            probe.phase = 210
            return
          }
          probe.phase = 211
          return
        }
        case 210: {
          if (win._dialogReveal < 0.999) return
          const deleteCard = probe.findNamed(win, "filePickerDeleteCard")
          probe.kv("deleteCardRevealed", deleteCard !== null && deleteCard.visible
            && deleteCard.opacity > 0.999 && Math.abs(deleteCard.scale - 1) < 0.001)
          win._escape()
          probe.kv("deleteDialogCancels", win.deleteOpen === false
            && probe.rowNamed("delete-me.txt") >= 0)
          const atDel = probe.rowNamed("delete-me.txt")
          win._openFolderMenu(win.rows[atDel], { x: 10, y: 10 })
          win._menuActivated({ payload: "delete" })
          win._deleteConfirmed()
          win._closeMenus()
          probe.kv("deleteDialogCloses", win.deleteOpen === false)
          probe.phase = 211
          return
        }
        case 211:
          if (!probe.settled() || win._deleting) return
          probe.kv("filePermanentDeleted", probe.rowNamed("delete-me.txt") < 0)
          probe.kv("permanentDeleteNotice",
            String(win.notice).includes("Deleted delete-me.txt"))
          probe.kv("permanentDeleteClearsSelection", win.selectedPaths.length === 0
            && win.selectedPath === "")
          const atTrash = probe.rowNamed("delete-dir")
          probe.kv("deleteDirListed", atTrash >= 0)
          if (atTrash >= 0) {
            win._selectIndex(atTrash, 0, true)
            const keyEvent = { key: Qt.Key_Delete, modifiers: 0, accepted: false }
            win._keyPressed(keyEvent)
            probe.kv("deleteKeyHandled", keyEvent.accepted === true)
          }
          probe.phase = 212
          return
        case 212:
          if (!probe.settled() || win._deleting) return
          probe.kv("folderTrashed", probe.rowNamed("delete-dir") < 0)
          probe.kv("trashNotice",
            String(win.notice).includes("Moved delete-dir to the Trash"))
          win._closeMenus()
          win._openPathPopup()
          win.pathDraft = probe.fixture + "/subdir/"
          probe.phase = 213
          return
        case 213: {
          if (!win.pathPopupOpen) {
            win._openPathPopup()
            win.pathDraft = probe.fixture + "/subdir/"
            return
          }
          if (win._completionLoading || win.pathSuggestions.length < 10) return
          const list = probe.findNamed(win, "filePickerPathSuggestList")
          const surface = probe.findNamed(win, "filePickerPathPopupSurface")
          const scrim = probe.findNamed(win, "filePickerPathScrim")
          const suggestion = probe.findNamed(win, "filePickerPathSuggestion")
          probe.kv("pathSuggestOverflow", list !== null
            && list.contentHeight > list.height + 1)
          probe.kv("pathWheelHandlersFound", surface !== null && scrim !== null
            && suggestion !== null)
          const down = { angleDelta: { x: 0, y: -120 },
            pixelDelta: { x: 0, y: 0 }, accepted: false }
          win._pathSuggestWheel(down)
          probe.kv("pathWheelScrollsList", list !== null && list.contentY > 0)
          probe.kv("pathWheelAccepted", down.accepted === true)
          if (list !== null) list.contentY = 0
          const up = { angleDelta: { x: 0, y: 120 },
            pixelDelta: { x: 0, y: 0 }, accepted: false }
          win._pathSuggestWheel(up)
          probe.kv("pathWheelUpClampsTop", list !== null
            && list.contentY === 0 && up.accepted === true)
          const blockedWheel = { angleDelta: { x: 0, y: -120 },
            pixelDelta: { x: 0, y: 0 }, accepted: false }
          win._pathScrimWheel(blockedWheel)
          probe.kv("pathScrimBlocksWheel", blockedWheel.accepted === true)
          win._closePathPopup()
          svc.dismiss()
          probe.phase = 22
          return
        }
        case 22:
          // Rapid open/close cycling: backend stop/start churn must not
          // strand a later visit (generation fencing under churn).
          if (probe.rapidCycles < 5) {
            if (svc.current !== null) {
              svc.dismiss()
            } else {
              probe.rapidCycles++
              probe.present({ id: 110 + probe.rapidCycles, title: "Rapid pick" })
            }
            return
          }
          probe.kv("rapidCyclesDone", probe.rapidCycles)
          if (svc.current !== null) svc.dismiss()
          probe.phase = 23
          return
        case 23:
          if (svc.current !== null) return
          probe.present({ id: 120, title: "After rapid pick" })
          probe.phase = 24
          return
        case 24:
          if (!probe.settled()) return
          probe.kv("afterRapidRows", win.rows.length)
          svc.dismiss()
          probe.phase = 25
          return
        case 25: {
          // Stale-dismiss seam (the PickerService-native form of the
          // shell bridge's reconnect dedupe/sync retirement): dismissIf
          // for a superseded id is inert, for the live id it settles.
          if (svc.current !== null) return
          probe.present({ id: 88, title: "Stale dismiss pick" })
          if (svc.current === null || svc.current.portalId !== 88) return
          probe.kv("stalePresented", true)
          probe.kv("staleDismissInert", svc.dismissIf(999) === false
            && svc.current !== null && svc.current.portalId === 88)
          probe.kv("dismissIfCurrentSettles", svc.dismissIf(88) === true
            && svc.current === null)
          probe.phase = 26
          return
        }
        case 26: {
          // Sequence seam + filter preselection: filters/choices/files
          // arrive as indexable non-array sequences (the QVariantList
          // shape the C++ bridge delivers), and currentFilterIndex=1
          // must preselect the second filter in the window.
          if (svc.current !== null) return
          probe.present({
            id: 89, title: "Sequence pick",
            filters: probe.seq([
              { name: "Text", patterns: probe.seq([{ type: 0, pattern: "*.txt" }]) },
              { name: "Images", patterns: probe.seq([{ type: 0, pattern: "*.png" }]) }
            ]),
            currentFilterIndex: 1,
            choices: probe.seq([
              { id: "fmt", selected: "binary",
                options: probe.seq([{ id: "utf8" }, { id: "binary" }]) }
            ]),
            files: probe.seq([])
          })
          probe.phase = 260
          return
        }
        case 260:
          if (svc.current === null || svc.current.portalId !== 89) return
          if (!probe.settled()) return
          probe.kv("seqFilterCount", svc.current.portalFilters.length)
          probe.kv("seqFilterPreselect", svc.current.portalFilters[Number(svc.current.filterIndex)].name)
          probe.kv("seqWinFilterIndex", win._filterIndex)
          probe.kv("seqActiveFilterName", win.activeFilter.name)
          probe.kv("seqChoicesArrive", svc.current.choices.length === 1
            && svc.current.choices[0].options.length === 2)
          probe.kv("seqFilterApplied", probe.rowNamed("pic.png") >= 0
            && probe.rowNamed("a.txt") < 0)
          probe.kv("seqFilterRows", win.rows.map(function(r) { return r.name }).join(","))
          svc.dismiss()
          probe.phase = 27
          probe.cancelStep = 0
          probe.cancelTicks = 0
          return
        case 27: {
          // Cancel during load (adapted): the shell surface presented
          // synchronously while content attached later; the portal
          // equivalent is dismissing before the first listing settles.
          // The visit must clear and a fresh present must settle normally.
          if (svc.current !== null && probe.cancelStep === 2) {
            if (!probe.settled()) return
            probe.kv("reaskAfterCancelSettles", win !== null && win.rows.length > 0)
            svc.dismiss()
            probe.phase = 28
            probe.parityStep = 0
            return
          }
          switch (probe.cancelStep) {
          case 0:
            probe.present({ id: 130, title: "Cancel load pick" })
            svc.dismiss()
            probe.kv("cancelDuringLoadCleared", svc.current === null)
            probe.cancelStep = 1
            return
          case 1:
            if (svc.current !== null) return
            if (++probe.cancelTicks < 3) return
            probe.present({ id: 131, title: "Reask pick" })
            probe.cancelStep = 2
            return
          }
          return
        }
        case 28: {
          // View parity (ported from the shell probe): Ctrl+1/2/3 drive
          // the same _setView action the toolbar cycle uses; the columns
          // menu opens at its invocation point; the filter menu fits its
          // widest entry and never narrows below its button. The menu /
          // art oracles are searched under the window item itself (the
          // portal window has no shell surface contentItem).
          if (svc.current === null) {
            probe.present({
              id: 140, title: "Parity pick",
              filters: [
                { name: "All files with a very long descriptive filter name",
                  patterns: [{ type: 0, pattern: "*.txt" }] },
                { name: "Text documents",
                  patterns: [{ type: 0, pattern: "*.md" }] }
              ],
              currentFilterIndex: 0
            })
            return
          }
          if (!probe.settled()) return
          const content = win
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
            // ToolTip bubbles reparent onto the window's content item
            // (an ancestor of the picker item here, not a descendant),
            // so the tip oracle searches the scene root. win.window is
            // null under the qs proxy window (the typed Window property
            // cannot hold a ProxiedWindow); the attached property can.
            const sceneWindow = Window.window
            let scene = (sceneWindow && sceneWindow.contentItem) ? sceneWindow.contentItem : content
            if (probe.findNamed(scene, "filePickerFilterTip") === null) {
              let top = win
              while (top && top.parent) top = top.parent
              if (top) scene = top
            }
            const tip = probe.findNamed(scene, "filePickerFilterTip")
            probe.kv("filterTipWindowNull", sceneWindow === null)
            probe.kv("filterTipSceneIsContent", scene === content)
            probe.kv("filterMenuAtLeastButton", menu !== null && field !== null
              && menu.width >= field.width - 0.5)
            probe.kv("filterMenuFitsWidest", menu !== null
              && menu.width >= menu.contentWidth + 2 * menu.padding - 0.5)
            probe.kv("filterMenuNotLeftPinned", menu !== null && menu.x > 50)
            probe.kv("filterTipSuppressed", tip !== null && tip.suppressed === true)
            probe.kv("filterMenuOpenState", menu !== null && menu.open === true)
            probe.kv("filterTipFound", tip !== null)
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
            svc.dismiss()
            probe.phase = 29
            return
          }
          }
          return
        }
        case 29: {
          // Single-filter footer geometry (ported): the hidden filter
          // button owns no footer space, so the path field spans up to
          // its normal margin from the Cancel button (no dead gap).
          if (svc.current === null) {
            probe.present({ id: 150, title: "Footer pick" })
            return
          }
          if (!probe.settled()) return
          const pathField = probe.findNamed(win, "filePickerPathField")
          const filterField = probe.findNamed(win, "filePickerFilterField")
          const cancelButton = probe.findNamed(win, "filePickerCancelButton")
          probe.kv("pathFieldFound", pathField !== null && cancelButton !== null)
          probe.kv("pathFieldSpansToCancel", pathField !== null && filterField !== null
            && cancelButton !== null && !filterField.visible && filterField.width === 0
            && Math.abs((pathField.x + pathField.width)
              - (cancelButton.x - pathField.anchors.rightMargin)) < 1.0)
          svc.dismiss()
          probe.done()
          return
        }
        // ---------------------------------------------------------- prefs set
        case 110:
          if (!svc._prefsLoaded) return
          probe.present({ id: 201, title: "Prefs pick", currentFolder: probe.prefsDir })
          probe.phase = 111
          return
        case 111: {
          if (!probe.settled()) return
          const p = svc.prefs
          probe.kv("setView", svc.setPref("view", "icons"))
          probe.kv("setSortKey", svc.setPref("sortKey", "size"))
          probe.kv("setSortDesc", svc.setPref("sortDescending", true))
          probe.kv("setShowHidden", svc.setPref("showHidden", true))
          probe.kv("setHiddenLast", svc.setPref("hiddenLast", true))
          probe.kv("setFoldersFirst", svc.setPref("foldersFirst", false))
          probe.kv("setPreview", svc.setPref("preview", false))
          probe.kv("setBookmarksOpen", svc.setPref("bookmarksOpen", false))
          probe.kv("setSidebarWidth", svc.setPref("sidebarWidth", 333))
          probe.kv("setZoom", svc.setPref("zoom", 3))
          const cols = Object.assign({}, p.columns, { size: 200, type: 180 })
          probe.kv("setColumns", svc.setPref("columns", cols))
          probe.kv("setColumnVisible", svc.setPref("columnVisible",
            { size: true, type: false, path: true, modified: false }))
          probe.kv("setLastDirs", svc.setPref("lastDirs",
            { probe: probe.prefsDir + "/sub" }))
          probe.kv("rejectZoomNull", svc.setPref("zoom", null) === false)
          probe.kv("rejectWidthBool", svc.setPref("sidebarWidth", true) === false)
          probe.kv("rejectBadView", svc.setPref("view", "tree") === false)
          svc.dismiss()
          // Persistence is a coalesced VbFileView write: DONE on this
          // tick races the flush, so wait for the observable boundary -
          // the prefs file carrying the written value (the portal
          // service's own file view is the reader that proves it).
          probe.phase = 112
          return
        }
        case 112: {
          if (++probe.flushWaits > 150) {
            probe.kv("flushPersisted", false)
            probe.done()
            return
          }
          let text = ""
          try { text = String(svc._prefsFile.text() ?? "") } catch (e) { text = "" }
          probe.kv("flushStateText", text.slice(0, 160).replace(/\n/g, " "))
          if (/"sidebarWidth"\s*:\s*333/.test(text)) {
            probe.kv("flushPersisted", true)
            probe.done()
          }
          return
        }
        // ------------------------------------------------------- corrupt
        case 120: {
          if (!svc._prefsLoaded) return
          const p = svc.prefs
          probe.kv("corruptView", p.view)
          probe.kv("corruptSortKey", p.sortKey)
          probe.kv("corruptSortDescending", p.sortDescending)
          probe.kv("corruptShowHidden", p.showHidden)
          probe.kv("corruptSidebarWidth", p.sidebarWidth)
          probe.kv("corruptZoom", p.zoom)
          probe.kv("corruptColSize", p.columns.size)
          probe.kv("corruptColType", p.columns.type)
          probe.kv("corruptColPath", p.columns.path)
          probe.kv("corruptColVisibleSize", p.columnVisible.size)
          probe.kv("corruptColVisibleType", p.columnVisible.type)
          probe.kv("corruptLastDirsGood", p.lastDirs.good ?? "")
          probe.kv("corruptLastDirsProto", Object.prototype.hasOwnProperty.call(p.lastDirs, "__proto__") ? "present" : "absent")
          probe.kv("corruptLastDirsNumeric", p.lastDirs.ok ?? "absent")
          // Picker prefs must not read the FM section (seeded 111 in
          // shell.jsonc); the corrupt file-picker.json owns the answer.
          probe.kv("independentOfFmSection", p.sidebarWidth !== 111)
          probe.present({ id: 204, title: "Corrupt usable pick",
            currentFolder: probe.prefsDir })
          probe.phase = 121
          return
        }
        case 121:
          if (!probe.settled()) return
          probe.kv("corruptUsable", win.rows.length > 0)
          svc.dismiss()
          probe.done()
          return
        // --------------------------------------------------------- check
        case 130: {
          if (!svc._prefsLoaded) return
          const p = svc.prefs
          probe.kv("restoredView", p.view)
          probe.kv("restoredSortKey", p.sortKey)
          probe.kv("restoredSortDescending", p.sortDescending)
          probe.kv("restoredShowHidden", p.showHidden)
          probe.kv("restoredHiddenLast", p.hiddenLast)
          probe.kv("restoredFoldersFirst", p.foldersFirst)
          probe.kv("restoredPreview", p.preview)
          probe.kv("restoredBookmarksOpen", p.bookmarksOpen)
          probe.kv("restoredSidebarWidth", p.sidebarWidth)
          probe.kv("restoredZoom", p.zoom)
          probe.kv("restoredColSize", p.columns.size)
          probe.kv("restoredColType", p.columns.type)
          probe.kv("restoredColVisibleType", p.columnVisible.type)
          probe.kv("restoredColVisibleModified", p.columnVisible.modified)
          probe.kv("restoredLastDirsProbe", p.lastDirs.probe ?? "")
          // Independence: the suite seeded shell.jsonc's fileManager
          // section (sidebarWidth 111) before this run; picker prefs
          // live in file-picker.json and must not move.
          probe.kv("pickerUnaffectedByFmWrite", svc.prefs.sidebarWidth === 333)
          // Bare portal request first (no currentFolder/currentFile):
          // lastDirs["probe"] from the set phase supplies the default
          // before any explicit visit overwrites it.
          probe.present({ id: 202, title: "Bare pick", appId: "probe",
            currentFolder: "", currentName: "" })
          probe.phase = 131
          return
        }
        case 131: {
          if (!probe.settled()) return
          probe.kv("lastDirsDefaultDir", win.dir)
          probe.kv("appliedSidebarWidth", win.sidebarWidth)
          probe.kv("appliedColSize", win._colWidths.size)
          probe.kv("appliedZoom", win.zoom)
          probe.kv("appliedView", win.prefs.view)
          svc.dismiss()
          probe.phase = 132
          return
        }
        case 132:
          if (svc.current !== null) return
          probe.present({ id: 203, title: "Explicit pick", appId: "probe",
            currentFolder: probe.prefsDir })
          probe.phase = 133
          return
        case 133: {
          if (!probe.settled()) return
          const names = win.rows.map(function(r) { return r.name })
          probe.kv("appliedShowHiddenListsHidden", names.indexOf(".hidden") >= 0)
          probe.kv("appliedSortLargestFirst", names[0] === "a.txt")
          probe.kv("appliedHiddenLast", names.indexOf(".hidden") === names.length - 1)
          // Consecutive invocation in the same session: change a pref,
          // close, reopen - the new visit must seed from it.
          svc.setPref("sidebarWidth", 222)
          svc.dismiss()
          probe.phase = 134
          return
        }
        case 134:
          if (svc.current !== null) return
          probe.present({ id: 205, title: "Reapplied pick", appId: "probe",
            currentFolder: probe.prefsDir })
          probe.phase = 135
          return
        case 135:
          if (!probe.settled()) return
          probe.kv("reappliedSidebarWidth", win.sidebarWidth)
          svc.dismiss()
          probe.phase = 136
          return
        case 136: {
          if (svc.current !== null) return
          const snap = Object.assign({}, svc.prefs)
          snap.lastDirs = {}
          probe.snapshot = JSON.stringify(snap)
          probe.phase = 138
          return
        }
        case 138:
          if (svc.current !== null) return
          // Portal-shaped request: explicit currentFolder wins, filter is
          // request-scoped, and only lastDirs[appId] may be recorded.
          probe.present({
            id: 91, appId: "org.example.Prefs", title: "Prefs portal pick",
            currentFolder: probe.otherDir, currentName: "",
            filters: [{ name: "Text", patterns: [{ type: 0, pattern: "*.txt" }] }],
            currentFilterIndex: 0
          })
          probe.phase = 139
          return
        case 139:
          if (svc.current === null || !probe.settled()) return
          probe.kv("portalFolderWins", win.dir)
          svc.dismiss()
          probe.phase = 140
          return
        case 140: {
          if (svc.current !== null) return
          const snap = Object.assign({}, svc.prefs)
          const recorded = snap.lastDirs["org.example.Prefs"] ?? ""
          snap.lastDirs = {}
          probe.kv("prefsUnchangedByRequests", JSON.stringify(snap) === probe.snapshot)
          probe.kv("portalLastDirRecorded", recorded)
          probe.kv("internalLastDirKept", svc.prefs.lastDirs.probe ?? "")
          probe.done()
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
