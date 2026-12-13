// Probe: entering rename in each view mode. The editor replaces the name
// label in the same slot, so its first line has to sit exactly where the
// label's text was, and only the base name is selected.
import QtQuick
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1180
  height: 760

  property var fm: null
  property var modes: ["details", "list", "icons"]
  property int modeIndex: 0
  property int tick: 0
  property int phase: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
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

  function findAllNamed(node, name, out) {
    const found = out || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) findAllNamed(kids[i], name, found)
    return found
  }

  function findByText(node, text) {
    if (!node) return null
    if (node.text === text) return node
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = findByText(kids[i], text)
      if (hit) return hit
    }
    return null
  }

  function modeName() {
    return probe.modes[probe.modeIndex]
  }

  function renameObject(mode) {
    return mode === "details" ? "fileManagerRowRename"
      : mode === "list" ? "fileManagerListRename" : "fileManagerGridRename"
  }

  function selectEntry() {
    probe.fm.selectedPaths = ["/tmp/rename-probe/photo.png"]
    probe.fm.selectedPath = "/tmp/rename-probe/photo.png"
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("zoom", 0)
    FileManagerApp.setPref("view", "details")
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.dir = "/tmp/rename-probe"
    // The fixture's folder is writable; rename now reads the directory
    // capability a real listing would have supplied.
    probe.fm.dirWritable = true
    probe.fm.baseEntries = [{ name: "photo.png", path: "/tmp/rename-probe/photo.png",
      isDir: false, size: 10, modified: 1, hidden: false, kind: "image",
      typeLabel: "PNG" }]
    probe.fm._rebuild()
    probe.fm.window.visible = true
    probe.phase = 1
    timer.start()
  }

  Timer {
    id: timer
    interval: 35
    repeat: true

    onTriggered: {
      probe.tick++
      const content = probe.fm?.window?.contentItem
      if (probe.phase === 1) {
        if (probe.tick < 3) return
        probe.phase = 2
        probe.tick = 0
        return
      }
      if (probe.phase === 2) {
        if (probe.tick === 1) {
          probe.fm._cancelRename()
          FileManagerApp.setPref("view", probe.modeName())
          probe.selectEntry()
          return
        }
        if (probe.tick === 5) {
          // Only the label in the mode being measured counts; the other views
          // keep their delegates alive, and a stale one would win the search.
          const mode = probe.modeName()
          const fields = probe.findAllNamed(content, probe.renameObject(mode))
          const label = fields.length > 0
            ? probe.findByText(fields[0].parent, "photo.png") : null
          probe.kv(mode + ".labelFound", label !== null)
          probe.selectEntry()
          probe.fm._renameSelection()
          return
        }
        if (probe.tick === 8) {
          const fields = probe.findAllNamed(content,
            probe.renameObject(probe.modeName())).filter(field => field.visible)
          const field = fields.length > 0 ? fields[0] : null
          const label = field !== null
            ? probe.findByText(field.parent, "photo.png") : null
          probe.kv(probe.modeName() + ".fieldFound", field !== null)
          if (field !== null && label !== null) {
            const fieldY = field.mapToItem(content, 0, 0).y
            const labelY = label.mapToItem(content, 0, 0).y
            probe.kv(probe.modeName() + ".aligned", Math.abs(fieldY - labelY) < 0.5
              && Math.abs(field.font.pixelSize - label.font.pixelSize) < 0.5)
            probe.kv(probe.modeName() + ".delta",
              Math.round((fieldY - labelY) * 10) / 10)
            probe.kv(probe.modeName() + ".baseSelected",
              field.selectionStart === 0 && field.selectionEnd === 5
              && field.selectedText === "photo")
          }
          probe.fm._cancelRename()
          probe.modeIndex++
          probe.tick = 0
          if (probe.modeIndex >= probe.modes.length) probe.phase = 3
          return
        }
        return
      }
      if (probe.phase === 3) {
        probe.kv("baseLengthDotfile", probe.fm._renameBaseLength(".bashrc") === 7)
        probe.kv("baseLengthLastExtension",
          probe.fm._renameBaseLength("archive.tar.gz") === 11)
        probe.kv("baseLengthNoExtension", probe.fm._renameBaseLength("README") === 6)
        timer.stop()
        console.log("##DONE##")
      }
    }
  }
}
