// Probe: committing a rename while the inline editor has focus. The editor
// owns Return; if the key bubbles on to the window it opens the path the
// rename is replacing, and the backend reports that path missing even though
// the rename succeeded. The suite creates VB_FM_RENAME_DIR with one file.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1180
  height: 760

  readonly property string fixture: String(Quickshell.env("VB_FM_RENAME_DIR") ?? "")
  property var fm: null
  property var notices: []
  property string oldPath: ""
  property int phase: 0
  property int tick: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function captureNotice() {
    const notice = String(probe.fm?.notice ?? "")
    if (notice !== "" && probe.notices.indexOf(notice) < 0)
      probe.notices.push(notice)
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    probe.phase = 1
    timer.start()
  }

  Timer {
    id: timer
    interval: 30
    repeat: true

    onTriggered: {
      probe.tick++
      const fm = probe.fm
      probe.captureNotice()
      if (probe.phase === 1) {
        fm._navigate(probe.fixture, false)
        probe.phase = 2
        probe.tick = 0
        return
      }
      if (probe.phase === 2) {
        if (fm.loading || fm.rows.length === 0) {
          if (probe.tick > 80) {
            probe.kv("loadTimeout", "rows=" + fm.rows.length + " err=" + fm.loadError)
            timer.stop()
            console.log("##DONE##")
          }
          return
        }
        probe.oldPath = fm.rows[0].path
        fm.selectedPaths = [probe.oldPath]
        fm.selectedPath = probe.oldPath
        fm._renameSelection()
        fm.renameDraft = "renamed.txt"
        fm._commitRename()
        // The Return the editor accepts, bubbling to the window's key handler
        // while the rename reply is still in flight.
        fm._keyPressed({ key: Qt.Key_Return, modifiers: 0, accepted: false })
        probe.phase = 3
        probe.tick = 0
        return
      }
      if (probe.phase === 3) {
        if ((fm.renameBusy || fm.rows.length === 0) && probe.tick < 60) return
        probe.phase = 4
        probe.tick = 0
        return
      }
      if (probe.phase === 4) {
        if (probe.tick < 12) return
        const rows = fm.rows
        probe.kv("renameNotice", probe.notices.join(" | "))
        probe.kv("renameQuiet", probe.notices.length === 0 && String(fm.notice ?? "") === "")
        probe.kv("renameLanded", rows.some(row => row.name === "renamed.txt"))
        probe.kv("renameOldGone", !rows.some(row => row.path === probe.oldPath))
        probe.kv("renameSettled", fm.renameBusy !== true && fm.renamingPath === "")
        timer.stop()
        console.log("##DONE##")
      }
    }
  }
}
