// Probe: F2 then Enter with no name change. The editor must consume Return;
// otherwise the listing opens the selected folder behind the editor.
// The suite creates VB_FM_RENAME_ENTER_DIR with a folder in it.
import QtQuick
import QtTest
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1180
  height: 760

  readonly property string fixture: String(Quickshell.env("VB_FM_RENAME_ENTER_DIR") ?? "")
  property var fm: null
  property bool opened: false
  property int phase: 0
  property int tick: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function findAllNamed(node, name, out) {
    const found = out || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    for (const kid of node.children || []) probe.findAllNamed(kid, name, found)
    return found
  }

  Component { id: fmComp; FileManagerWindow {} }
  TestCase { id: pointer; when: false }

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

  Timer {
    id: timer
    interval: 70
    repeat: true
    running: false

    onTriggered: {
      probe.tick++
      try {
        const fm = probe.fm
        const content = fm?.window?.contentItem
        if (probe.phase === 1) {
          if (!content || probe.tick < 3) return
          fm.dir = probe.fixture
          fm.dirWritable = true
          fm.baseEntries = [{ name: "keepdir", path: probe.fixture + "/keepdir",
            isDir: true, size: 10, modified: 1, hidden: false, kind: "folder",
            typeLabel: "Folder" }]
          fm._rebuild()
          probe.phase = 2
          probe.tick = 0
          return
        }
        if (probe.phase === 2) {
          if (probe.tick < 3) return
          const path = probe.fixture + "/keepdir"
          fm.selectedPaths = [path]
          fm.selectedPath = path
          fm._renameSelection()
          probe.phase = 3
          probe.tick = 0
          return
        }
        if (probe.phase === 3) {
          const fields = probe.findAllNamed(content, "fileManagerRowRename")
          const field = fields.find(candidate => candidate.visible)
          if (!field) {
            if (probe.tick > 40) {
              probe.kv("field.found", false)
              timer.stop()
              console.log("##DONE##")
            }
            return
          }
          if (probe.tick < 5) return
          field.forceActiveFocus()
          field.select(0, fm._renameBaseLength(field.text))
          pointer.keyClick(Qt.Key_Return)
          probe.phase = 4
          probe.tick = 0
          return
        }
        if (probe.phase === 4) {
          if (probe.tick < 12) return
          probe.kv("rename.unchanged", fm.renameDraft === "")
          probe.kv("rename.editorClosed", fm.renamingPath === "")
          probe.kv("rename.noHistory", fm._undoStack.length === 0)
          probe.kv("rename.didNotOpen", fm.dir === probe.fixture)
          timer.stop()
          console.log("##DONE##")
        }
      } catch (error) {
        probe.kv("probe.error", error)
        timer.stop()
        console.log("##DONE##")
      }
    }
  }
}
