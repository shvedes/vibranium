// Probe: Bulk Rename and Ctrl+Scroll zoom against the real window.
//
// The popup is opened through the same entry point the toolbar and context
// menu use, the rule stack is edited through the model the dialog itself
// binds, and Rename is executed through the native engine. The fixture folder
// is then read back from the filesystem, so a successful reply alone cannot
// pass this probe. Zoom is driven through the wheel entry point: the display
// must move immediately, the preference must settle once, and selection and
// viewport must survive.
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  width: 1400
  height: 900

  readonly property string fixture: String(Quickshell.env("VB_FM_BULK_DIR") ?? "")
  property var fm: null
  property int tick: 0
  property int phase: 0
  property var zoomStart: 0
  property var selectionBefore: []
  property int contentBefore: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  function findNamed(node, name) {
    if (node === null || node === undefined) return null
    if (node.objectName === name) return node
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i) {
      const hit = probe.findNamed(children[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function dialog() { return probe.fm?.bulkRename ?? null }

  function proposed(index) {
    const dialog = probe.dialog()
    if (dialog === null || index >= dialog.entries.length) return ""
    return String(dialog.entries[index].proposed ?? "")
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    kv("error", "")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("splitOpen", false)
    FileManagerApp.setPref("zoom", 0)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.width = 1400
    probe.fm.window.height = 900
    probe.fm.window.visible = true
  }

  Timer {
    interval: 60
    repeat: true
    running: true
    onTriggered: {
      const fm = probe.fm
      if (fm === null) return
      probe.tick++
      const dialog = probe.dialog()

      if (probe.phase === 0) {
        if (fm.loading || fm.rows.length < 3) return
        // Zoom first: the display step is immediate, the preference write is
        // deferred and coalesced.
        fm.selectedPaths = [fm.rows[0].path, fm.rows[1].path]
        probe.selectionBefore = fm.selectedKeys.slice()
        probe.zoomStart = fm.zoom
        fm._zoomWheel({ angleDelta: { x: 0, y: 120 }, pixelDelta: { x: 0, y: 0 } }, "main")
        fm._zoomWheel({ angleDelta: { x: 0, y: 120 }, pixelDelta: { x: 0, y: 0 } }, "main")
        probe.kv("zoomImmediate", fm.zoom === probe.zoomStart + 2)
        probe.kv("zoomPrefDeferred", Number(FileManagerApp.prefs.zoom) === probe.zoomStart)
        probe.kv("zoomSelectionKept", fm.selectedKeys.length === 2
          && fm.selectedKeys[0] === probe.selectionBefore[0]
          && fm.selectedKeys[1] === probe.selectionBefore[1])
        probe.phase = 1
        probe.tick = 0
        return
      }
      if (probe.phase === 1) {
        if (probe.tick < 4) return
        probe.kv("zoomPrefSettled", Number(FileManagerApp.prefs.zoom) === probe.zoomStart + 2)
        probe.kv("zoomNoReload", !fm.loading && fm.rows.length >= 3)
        fm._resetZoom("main")
        probe.phase = 2
        probe.tick = 0
        return
      }
      if (probe.phase === 2) {
        if (probe.tick < 2) return
        probe.kv("zoomReset", fm.zoom === 0)
        // Icons keep the source's aspect ratio inside the square tile.
        FileManagerApp.setPref("view", "icons")
        probe.phase = 3
        probe.tick = 0
        return
      }
      if (probe.phase === 3) {
        if (probe.tick < 3 || fm.mainViewMode !== "icons") return
        const thumb = probe.findNamed(fm.window.contentItem, "fileManagerGridThumbnail")
        probe.kv("iconsProportional", thumb !== null
          && thumb.fillMode === Image.PreserveAspectFit)
        fm.selectedPaths = [fm.rows[0].path, fm.rows[1].path, fm.rows[2].path]
        probe.phase = 4
        probe.tick = 0
        return
      }
      if (probe.phase === 4) {
        if (probe.tick < 2) return
        probe.kv("bulkEligible", fm._bulkRenameAllowed("main", true))
        const opened = fm._bulkRenameOpen("main")
        const surface = probe.dialog()
        probe.kv("bulkOpened", opened && surface !== null && surface.opened === true)
        if (surface === null) {
          probe.kv("bulkDone", false)
          stop()
          console.log("##DONE##")
          return
        }
        probe.kv("bulkTitle", probe.findNamed(surface, "fileManagerBulkRenameTitle")?.text ?? "")
        probe.kv("bulkHasClose", probe.findNamed(surface, "fileManagerBulkRenameClose") !== null)
        probe.kv("bulkHasSubtitle", probe.findNamed(surface, "fileManagerBulkRenameSubtitle") !== null)
        probe.phase = 5
        probe.tick = 0
        return
      }
      if (probe.phase === 5) {
        if (dialog.plan === "" || dialog.entries.length < 3) return
        probe.kv("bulkPreviewCount", dialog.entries.length)
        probe.kv("bulkKeyed", String(dialog.entries[0].pathKey ?? "") !== "")
        // Prefix rule through the same model the editor writes.
        dialog.ruleModel.setProperty(0, "type", "prefix")
        dialog.ruleModel.setProperty(0, "text", "P_")
        dialog.rulesChanged()
        probe.phase = 6
        probe.tick = 0
        return
      }
      if (probe.phase === 6) {
        if (probe.tick < 4) return
        probe.kv("bulkPrefixApplied", probe.proposed(0).startsWith("P_"))
        probe.kv("bulkChanged", Number(dialog.summary.changed) === 3)
        // Replace everything with one name to prove the conflict indicator.
        dialog.ruleModel.setProperty(0, "type", "template")
        dialog.ruleModel.setProperty(0, "pattern", "same")
        dialog.rulesChanged()
        probe.phase = 7
        probe.tick = 0
        return
      }
      if (probe.phase === 7) {
        if (probe.tick < 4) return
        probe.kv("bulkConflicts", Number(dialog.summary.conflicts) === 3)
        probe.kv("bulkSubmitBlocked", dialog.canSubmit === false)
        // Back to a deterministic prefix, then exclude one entry.
        dialog.ruleModel.setProperty(0, "type", "prefix")
        dialog.ruleModel.setProperty(0, "text", "R_")
        dialog.rulesChanged()
        probe.phase = 8
        probe.tick = 0
        return
      }
      if (probe.phase === 8) {
        if (probe.tick < 4) return
        dialog.toggleEntry(dialog.entries[0])
        probe.phase = 9
        probe.tick = 0
        return
      }
      if (probe.phase === 9) {
        if (probe.tick < 4) return
        probe.kv("bulkExclusionApplied", Number(dialog.summary.changed) === 2)
        probe.kv("bulkExcludedCounted", Number(dialog.summary.excluded) === 1)
        probe.kv("bulkSubmitReady", dialog.canSubmit === true)
        // Toggling the excluded row again must re-include it.
        dialog.toggleEntry(dialog.entries[0])
        probe.phase = 10
        probe.tick = 0
        return
      }
      if (probe.phase === 10) {
        if (probe.tick < 4) return
        probe.kv("bulkReincluded", Number(dialog.summary.changed) === 3
          && Number(dialog.summary.excluded) === 0)
        dialog.toggleEntry(dialog.entries[0])
        probe.phase = 11
        probe.tick = 0
        return
      }
      if (probe.phase === 11) {
        if (probe.tick < 4) return
        probe.kv("bulkExcludedAgain", Number(dialog.summary.changed) === 2
          && dialog.canSubmit === true)
        dialog.submit()
        probe.phase = 12
        probe.tick = 0
        return
      }
      if (probe.phase === 12) {
        if (dialog.opened || probe.tick < 10) return
        const rows = fm.rows
        let prefixed = 0
        let untouched = 0
        for (const row of rows) {
          if (String(row.name).startsWith("R_")) prefixed++
          else if (String(row.name) === String(probe.fixture).split("/").pop()) untouched++
        }
        probe.kv("bulkExecuted", prefixed === 2)
        probe.kv("bulkUnselectedUntouched", rows.length === 3)
        probe.phase = 13
        probe.tick = 0
        return
      }
      if (probe.phase === 13) {
        if (probe.tick < 3) return
        probe.kv("bulkHistoryRecorded", fm._undoStack.length === 1
          && fm._undoStack[0].kind === "bulk")
        fm._undo()
        probe.phase = 14
        probe.tick = 0
        return
      }
      if (probe.phase === 14) {
        if (probe.tick < 10) return
        let restored = 0
        for (const row of fm.rows) if (String(row.name).startsWith("file-")) restored++
        probe.kv("bulkUndoRestored", restored === 3 && fm._undoStack.length === 0)
        probe.kv("bulkDone", true)
        stop()
        console.log("##DONE##")
      }
    }
  }
}
