// Probe: cutting entries dims them to 70% instead of showing a notice, the
// change fades under the motion policy, and a later copy clears the cut state.
// The suite creates VB_FM_CUT_DIR with two files.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1180
  height: 760

  readonly property string fixture: String(Quickshell.env("VB_FM_CUT_DIR") ?? "")
  property var fm: null
  property int phase: 0
  property int tick: 0
  property bool fadedSeen: false
  property int fadeFrames: 0
  property real finalOpacity: 1
  property real otherOpacity: 1
  property string noticeAfterCut: "unset"
  property string pathA: ""
  property string pathB: ""

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function allNamed(node, name, out) {
    const found = out || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++)
      probe.allNamed(kids[i], name, found)
    return found
  }

  function rowFor(path) {
    const rows = probe.allNamed(probe.fm.window.contentItem, "fileManagerFileRow", [])
    for (let i = 0; i < rows.length; i++) {
      if (String(rows[i].entry?.path ?? "") === path) return rows[i]
    }
    return null
  }

  function finish(error) {
    probe.kv("probe.error", error)
    console.log("##DONE##")
    timer.stop()
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    probe.phase = 1
    timer.start()
  }

  // A 30 ms timer can be delayed past the 120 ms fade on a loaded host, which
  // would only ever see its endpoints. Observing per frame records a value
  // strictly between rest and the cut state while the animation runs.
  FrameAnimation {
    running: probe.phase === 3
    onTriggered: {
      const row = probe.rowFor(probe.pathA)
      if (row && row.opacity > 0.5 && row.opacity < 1) probe.fadedSeen = true
      if (++probe.fadeFrames >= 8) {
        probe.phase = 4
        probe.tick = 0
        probe.fadeFrames = 0
      }
    }
  }

  Timer {
    id: timer
    interval: 30
    repeat: true

    onTriggered: {
      probe.tick++
      const fm = probe.fm
      if (probe.phase === 1) {
        fm._navigate(probe.fixture, false)
        probe.phase = 2
        probe.tick = 0
        return
      }
      if (probe.phase === 2) {
        if (fm.loading || fm.rows.length < 2) {
          if (probe.tick > 80) probe.finish("load timeout rows=" + fm.rows.length)
          return
        }
        probe.pathA = String(fm.rows[0].path)
        probe.pathB = String(fm.rows[1].path)
        const toolRow = fm.rows.find(row => row.name === "tool")
        const scriptRow = fm.rows.find(row => row.name === "run.sh")
        probe.kv("binaryKind", toolRow !== undefined && toolRow.kind === "binary"
          && fm._iconOf(toolRow) === "file-binary")
        probe.kv("executableGreen", toolRow !== undefined && scriptRow !== undefined
          && fm._iconColorKey(toolRow) === "green"
          && fm._iconColorKey(scriptRow) === "green")
        const pyRow = fm.rows.find(row => row.name === "py_script")
        probe.kv("scriptKind", pyRow !== undefined && pyRow.kind === "script"
          && fm._iconOf(pyRow) === "file-code")
        const linkRow = fm.rows.find(row => row.name === "tool-link")
        probe.kv("symlinkNeutral", linkRow !== undefined
          && linkRow.isSymlink === true
          && fm._iconColorKey(linkRow) === "foreground_1")
        const readOnlyRow = fm.rows.find(row => row.name === "readonly.txt")
        if (readOnlyRow !== undefined) {
          fm.selectedPaths = [readOnlyRow.path]
          fm.selectedPath = readOnlyRow.path
          const readOnlyEntries = fm._rowEntry()
          const readOnlyAction = payload => readOnlyEntries.find(entry => entry.payload === payload)
          // Operation-specific capabilities: the entry's own write bit
          // does not gate rename/delete/cut (the parent directory is
          // writable, and unlink never opens the entry) nor copy (the
          // entry is readable). Only the parent's capability decides.
          probe.kv("readOnlyMenu", readOnlyRow.writable === false
            && ["rename", "delete", "cut", "copy"].every(payload =>
              readOnlyAction(payload)?.enabled !== false)
            && readOnlyAction("open")?.enabled !== false
            && readOnlyAction("copyPath")?.enabled !== false)
        } else {
          probe.kv("readOnlyMenu", false)
        }
        fm.selectedPaths = [probe.pathA]
        fm.selectedPath = probe.pathA
        // The cut action ends in exactly these two writes; the system
        // clipboard handoff is skipped here because headless runs have no
        // wl-copy and the notice it raises is not the cut notice.
        fm.clipboardPaths = [probe.pathA]
        fm.clipboardCut = true
        probe.noticeAfterCut = String(fm.notice ?? "")
        probe.phase = 3
        probe.tick = 0
        return
      }
      // Phase 3 is advanced by the frame observer below, so the fade is
      // sampled on the same clock that drives it.
      if (probe.phase === 3) return
      if (probe.phase === 4) {
        if (probe.tick < 8) return
        const a = probe.rowFor(probe.pathA)
        const b = probe.rowFor(probe.pathB)
        probe.finalOpacity = a ? a.opacity : -1
        probe.otherOpacity = b ? b.opacity : -1
        probe.kv("cutQuiet", probe.noticeAfterCut === "")
        probe.kv("cutOpacity", Math.abs(probe.finalOpacity - 0.5) < 0.01)
        probe.kv("cutOnlyTarget", Math.abs(probe.otherOpacity - 1) < 0.01)
        fm.selectedPaths = [probe.pathB]
        fm.selectedPath = probe.pathB
        fm.clipboardPaths = [probe.pathB]
        fm.clipboardCut = false
        probe.phase = 5
        probe.tick = 0
        return
      }
      if (probe.phase === 5) {
        if (probe.tick < 8) return
        const a = probe.rowFor(probe.pathA)
        probe.kv("cutCleared", a !== null && Math.abs(a.opacity - 1) < 0.01)
        probe.kv("cutStillQuiet", String(fm.notice ?? "") === "")
        probe.kv("cutFaded", probe.fadedSeen)
        fm._runTransfer([probe.pathA], probe.fixture, false, true)
        probe.phase = 6
        probe.tick = 0
        return
      }
      if (probe.phase === 6) {
        if (probe.tick < 10) return
        if (!fm.operationBusy && fm.rows.length >= 5) {
          const picked = fm.selectedPaths.slice()
          probe.kv("transferSelected", picked.length === 1
            && picked[0] !== probe.pathA && picked[0] !== probe.pathB)
          probe.kv("transferDeselects", fm._selectedLookup[probe.pathB] !== true)
          fm._navigate("/dev", false)
          probe.phase = 7
          probe.tick = 0
          return
        }
        if (probe.tick > 120) probe.finish("transfer timeout")
        return
      }
      if (probe.phase === 7) {
        if (fm.loading || fm.dir !== "/dev") {
          if (probe.tick > 120) probe.finish("dev timeout")
          return
        }
        const deviceEntry = fm.rows.find(row => String(row.name) === "null")
        probe.kv("deviceKind", deviceEntry !== undefined
          && String(deviceEntry.kind) === "device")
        probe.kv("deviceYellow", deviceEntry !== undefined
          && fm._iconColorKey(deviceEntry) === "yellow")
        if (deviceEntry !== undefined) {
          fm.selectedPaths = [deviceEntry.path]
          fm.selectedPath = deviceEntry.path
          const deviceEntries = fm._rowEntry()
          const deviceAction = payload => deviceEntries.find(entry => entry.payload === payload)
          probe.kv("deviceMenu", ["open", "cut", "copy", "rename", "delete"]
            .every(payload => deviceAction(payload)?.enabled === false)
            && deviceAction("copyPath")?.enabled !== false)
        } else {
          probe.kv("deviceMenu", false)
        }
        probe.finish("")
      }
    }
  }
}
