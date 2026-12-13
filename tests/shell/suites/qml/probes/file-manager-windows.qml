pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.fileManager

// Multi-window probe: independent windows on the one shared backend,
// per-window close protection, mounted Open-in menus, read-only
// capability wiring and Ctrl+N.

Item {
  id: probe

  readonly property string dirA: Quickshell.env("VB_FM_WIN_A")
  readonly property string dirASub: Quickshell.env("VB_FM_WIN_A_SUB")
  readonly property string dirB: Quickshell.env("VB_FM_WIN_B")
  readonly property string dirRO: Quickshell.env("VB_FM_WIN_RO")
  readonly property string fileRO: Quickshell.env("VB_FM_WIN_RO_FILE")

  property bool opened: false
  property int phase: 0
  property string idA: ""
  property string idB: ""
  property string idRO: ""
  property int backendPid: 0
  property bool capsAnswered: false
  property bool capsRenameBlocked: false
  property bool capsCreateBlocked: false
  property int _waitTicks: 0
  property var _cachedRows: null

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  function win(id) {
    return FileManagerApp._windowFor(id)
  }

  function listed(holder, dir) {
    return holder !== null && holder !== undefined && holder.dir === dir
      && !holder.loading && holder.rows.length > 0
  }

  function cascadeLabels(entries) {
    const group = (entries ?? []).find(entry => entry.payload === "openIn")
    if (!group?.cascade) return ""
    return group.cascade.map(entry => String(entry.label ?? "")).join("|")
  }

  Connections {
    target: FileManagerBackend
    function onEvent(frame) {
      if (frame.event === "ready") probe.backendPid = frame.pid
    }
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    probe.report("probe.error", "")
  }

  Timer {
    interval: 16
    repeat: true
    running: true

    onTriggered: {
      if (!probe.opened) {
        if (FileManagerApp._statusIcons.warmerAt(0)?.status === Image.Ready) {
          probe.opened = true
          FileManagerApp.openPath(probe.dirA)
          probe.idA = FileManagerApp._activeWindowId
        }
        return
      }
      const a = probe.win(probe.idA)
      if (probe.phase === 0) {
        if (!probe.listed(a, probe.dirA) || probe.backendPid === 0) return
        probe.report("backendReady", probe.backendPid > 0)
        FileManagerApp.newWindow(probe.dirB)
        probe.idB = FileManagerApp._activeWindowId
        probe.phase = 1
      } else if (probe.phase === 1) {
        const b = probe.win(probe.idB)
        if (!probe.listed(b, probe.dirB)) return
        probe.report("twoWindows", FileManagerApp.windowIds.length === 2)
        probe.report("independentDirs", a.dir === probe.dirA && b.dir === probe.dirB)
        probe.report("backendShared", FileManagerBackend.ready)
        a._openPath(probe.dirASub)
        probe.phase = 2
      } else if (probe.phase === 2) {
        const b = probe.win(probe.idB)
        if (!probe.listed(a, probe.dirASub)) return
        probe.report("firstWindowNavigated", a.dir === probe.dirASub)
        probe.report("secondWindowUnaffected", b.dir === probe.dirB)
        // Ctrl+N from the first window opens another.
        a._keyPressed({ key: Qt.Key_N, modifiers: Qt.ControlModifier, accepted: false })
        probe.report("ctrlNNewWindow", FileManagerApp.windowIds.length === 3)
        probe.idRO = FileManagerApp.windowIds[2]
        probe.phase = 25
      } else if (probe.phase === 25) {
        // The Ctrl+N window's content attaches asynchronously; send it
        // to the read-only dir once its window exists.
        const ro = probe.win(probe.idRO)
        if (ro === null || ro === undefined) return
        ro._openPath(probe.dirRO)
        probe.phase = 3
      } else if (probe.phase === 3) {
        const ro = probe.win(probe.idRO)
        if (ro === null || ro === undefined || ro.dir !== probe.dirRO || ro.loading) return
        probe.report("readOnlyDirListed", ro.rows.length > 0)
        probe.report("readOnlyCannotCreate", ro.canCreateHere === false)
        const create = ro._emptyMenuEntries().find(entry => entry.payload === "mkdir")
        probe.report("readOnlyCreateDisabled", create?.enabled === false)
        probe.report("readOnlyCreateTip", String(create?.disabledTip ?? "").length > 0)
        FileManagerBackend.request("capabilities", { path: probe.fileRO }, result => {
          probe.capsRenameBlocked = result.rename === false && result.remove === false
          probe.capsAnswered = true
        }, () => { probe.capsAnswered = true })
        FileManagerBackend.request("capabilities", { path: probe.dirRO }, result => {
          probe.capsCreateBlocked = result.create === false
            && String(result.createReason ?? "") !== ""
        }, () => {})
        probe.phase = 4
      } else if (probe.phase === 4) {
        if (!probe.capsAnswered) return
        probe.report("capabilitiesBlockEntryRemove", probe.capsRenameBlocked)
        probe.report("capabilitiesBlockCreate", probe.capsCreateBlocked)
        // Mounted entries reuse the regular Open in group.
        a._openDeviceMenu({ label: "Disk", path: probe.dirA, mounted: true,
          icon: "hard-drive" }, { x: 10, y: 10 })
        probe.report("deviceOpenIn", probe.cascadeLabels(a._menuEntries))
        a._openNetworkMenu({ label: "Share", uri: "smb://example.test/share",
          mounted: true, pinned: false }, { x: 10, y: 10 })
        probe.report("networkOpenIn", probe.cascadeLabels(a._menuEntries))
        probe.phase = 44
      } else if (probe.phase === 44) {
        // First visit probes the backend; the reply lands in the cache.
        if (a._mediaCache.size === 0) {
          if ((++probe._waitTicks) === 1) {
            const row = a.rows.find(r => String(r.path ?? "").endsWith("s.txt"))
            a.selectedPaths = [row.path]
            a.selectedPath = row.path
            a._refreshPreview()
          }
          if (probe._waitTicks < 100) return
        }
        probe.report("mediaCacheWarmed", a._mediaCache.size > 0)
        probe._cachedRows = a.mediaRows
        probe.phase = 441
      } else if (probe.phase === 441) {
        // Re-selecting the same file paints from cache synchronously:
        // the rows array is the cached instance in the same turn.
        a.selectedPaths = []
        a.selectedPath = ""
        a._refreshPreview()
        const row = a.rows.find(r => String(r.path ?? "").endsWith("s.txt"))
        a.selectedPaths = [row.path]
        a.selectedPath = row.path
        a._refreshPreview()
        probe.report("mediaCacheHitInstant", a.mediaRows === probe._cachedRows)
        probe.phase = 45
      } else if (probe.phase === 45) {
        // With the preference on, an external open takes a new tab in
        // the active window instead of spawning another window.
        const act = FileManagerApp._activeWindow()
        const before = FileManagerApp.windowIds.length
        const tabsBefore = act.tabs.length
        FileManagerApp.setPref("openNewTabInstead", true)
        FileManagerApp.openPathInNewWindow(probe.dirB)
        probe.report("prefTabNoWindow", FileManagerApp.windowIds.length === before)
        probe.report("prefTabAdded", act.tabs.length === tabsBefore + 1)
        FileManagerApp.setPref("openNewTabInstead", false)
        probe.phase = 46
      } else if (probe.phase === 46) {
        // Preview token discipline: only the owning window moves/ends it.
        FileDragPreview.begin("win-x", "a.txt", "file", false, 1, 10, 20)
        FileDragPreview.move("win-other", 99, 99)
        const unmoved = FileDragPreview.x === 10 && FileDragPreview.y === 20
        FileDragPreview.move("win-x", 30, 40)
        FileDragPreview.end("win-other")
        const stillActive = FileDragPreview.active && FileDragPreview.x === 30
        FileDragPreview.dropEnter()
        const hovered = FileDragPreview.dropHover === 1
        FileDragPreview.dropLeave()
        FileDragPreview.dropLeave()
        const unhovered = FileDragPreview.dropHover === 0
        FileDragPreview.end("win-x")
        probe.report("previewTokenDiscipline", unmoved && stillActive
          && !FileDragPreview.active)
        probe.report("previewHoverGate", hovered && unhovered
          && FileDragPreview.dropHover === 0)
        // A native drop onto the second window copies in, through the
        // same conflict-checked transfer as a pane drop.
        const b = probe.win(probe.idB)
        const accepted = b._dropExternalUrls(["file://" + probe.dirA + "/a.txt"],
          b.surfaceContent.width / 2, b.surfaceContent.height / 2, 0)
        probe.report("externalDropAccepted", accepted === true)
        probe._waitTicks = 0
        probe.phase = 47
      } else if (probe.phase === 47) {
        // The drop starts an asynchronous, conflict-checked copy. Wait
        // for the resulting model state (the copied row appears in the
        // destination listing) on a bounded deadline — not one 16ms
        // tick after starting the transfer.
        const b = probe.win(probe.idB)
        const landed = b !== null && b !== undefined && !b.loading
          && b.rows.some(row => String(row.path ?? "") === probe.dirB + "/a.txt")
        if (landed) {
          probe.report("externalDropLanded", true)
          probe.phase = 5
        } else if (++probe._waitTicks > 400) {
          probe.report("externalDropLanded", false)
          probe.phase = 5
        }
      } else if (probe.phase === 5) {
        // Closing one window leaves the others and the backend alive.
        const closed = FileManagerApp.requestCloseWindow(probe.idB)
        probe.report("closeOneWindow", closed === true)
        probe.phase = 6
      } else if (probe.phase === 6) {
        probe.report("oneWindowClosed", FileManagerApp.windowIds.length === 2)
        probe.report("backendSurvivesClose", FileManagerBackend.ready
          && probe.backendPid > 0)
        probe.report("survivorStillListed", probe.win(probe.idA)?.dir === probe.dirASub)
        FileManagerApp.close()
        probe.phase = 7
      } else {
        if (FileManagerBackend.stopping) return
        probe.report("backendStopsAfterLast", !FileManagerBackend.ready
          && !FileManagerBackend._proc.running)
        probe.report("facadeHidden", !FileManagerApp.visible)
        console.log("##DONE##")
        stop()
      }
    }
  }
}
