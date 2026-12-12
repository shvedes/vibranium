pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  readonly property string fixture: Quickshell.env("VB_FM_PREVIEW_DIR")
  readonly property var holder: FileManagerApp.controller?.window ?? null
  readonly property string audioDir: probe.fixture + "/audio"
  readonly property string longName: "This is a longer preview filename for resizing.wav"
  readonly property string shortName: "Clip.wav"
  property string sourceTab: ""
  property int phase: 0

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  function showsAudio(item) {
    // The Audio row renders as a static label plus a scrolling value.
    if (item.visible && String(item.text ?? "").startsWith("Audio:")) return true
    return item.children.some(child => probe.showsAudio(child))
  }

  function previewName(item) {
    if (item.objectName === "fileManagerPreviewName") return item
    for (const child of item.children) {
      const found = probe.previewName(child)
      if (found) return found
    }
    return null
  }

  function innerElide(item) {
    if (item === null || item === undefined) return -1
    if (item.elide !== undefined && item.paintedWidth !== undefined) return item.elide
    for (const child of item.children) {
      const found = probe.innerElide(child)
      if (found !== -1) return found
    }
    return -1
  }

  function rowIndex(name) {
    const rows = probe.holder?.rows ?? []
    for (let i = 0; i < rows.length; i++) {
      if (String(rows[i].name) === name) return i
    }
    return -1
  }

  function select(name) {
    const at = probe.rowIndex(name)
    if (at < 0) return false
    probe.holder._selectIndex(at, 0, true)
    return true
  }

  Component.onCompleted: {
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("preview", true)
    FileManagerApp.openPath(probe.audioDir)
  }

  Timer {
    running: true
    repeat: true
    interval: 20

    onTriggered: {
      const fm = probe.holder
      if (!fm || fm.loading) return
      if (probe.phase === 0) {
        if (fm.dir !== probe.audioDir || probe.rowIndex(probe.longName) < 0) return
        probe.sourceTab = fm.activeTabId
        probe.select(probe.longName)
        probe.phase = 1
      } else if (probe.phase === 1) {
        if (!probe.showsAudio(fm.window.contentItem)) return
        probe.report("selectionMedia", true)
        // Both preview widths stay inside the docked range. The window is
        // 1180 wide; a pane of 490 (previously used here) pushes the layout
        // over its comfortable budget, so the compact layout removes the
        // preview from the body entirely and the probe then waited forever
        // for a pane it had just hidden. 160 overflows the long name, 300
        // fits the short one, and neither crosses the threshold.
        fm.previewWidth = 160
        probe.phase = 2
      } else if (probe.phase === 2) {
        const label = probe.previewName(fm.window.contentItem)
        if (label === null || label.width >= label.implicitWidth) return
        // No elision in the preview title: an overflowing name marquees
        // with the full text travelling (elide off while travelling).
        probe.report("narrowNameScrolls", label.scrollable === true
          && probe.innerElide(label) === Text.ElideNone)
        // Widening the pane past the natural width parks the marquee
        // and shows the whole title static. The sidebar closes first
        // so the wide pane stays docked instead of flipping compact.
        FileManagerApp.setPref("sidebarOpen", false)
        fm.previewWidth = 460
        probe.phase = 25
      } else if (probe.phase === 25) {
        const label = probe.previewName(fm.window.contentItem)
        if (label === null || label.overflow > 0) return
        probe.report("resizeStopsScroll", label.overflow === 0
          && !label.scrollable && label._offset === 0)
        fm.previewWidth = 300
        probe.select(probe.shortName)
        probe.phase = 3
      } else if (probe.phase === 3) {
        if (!String(fm.selectedPath ?? "").endsWith(probe.shortName)) return
        const label = probe.previewName(fm.window.contentItem)
        if (label === null || label.text !== probe.shortName) return
        if (label.width < label.implicitWidth) return
        probe.report("wideNameStaysStill",
          label.overflow === 0 && !label.scrollable && label._offset === 0)
        probe.select(probe.longName)
        probe.phase = 4
      } else if (probe.phase === 4) {
        if (!String(fm.selectedPath ?? "").endsWith(probe.longName)) return
        fm._newTab(probe.fixture + "/other", true)
        probe.phase = 5
      } else if (probe.phase === 5) {
        if (fm.dir !== probe.fixture + "/other" || fm.rows.length !== 1) return
        probe.report("selectionCleared", fm.mediaRows.length === 0)
        fm._activateTab(probe.sourceTab)
        probe.phase = 6
      } else if (probe.phase === 6) {
        if (!probe.showsAudio(fm.window.contentItem)) return
        probe.report("restoredMedia", true)
        FileManagerApp.setPref("preview", false)
        probe.phase = 7
      } else if (probe.phase === 7) {
        if (fm.mediaRows.length !== 0) return
        probe.report("hiddenMediaCleared", true)
        FileManagerApp.setPref("preview", true)
        probe.phase = 8
      } else {
        if (!probe.showsAudio(fm.window.contentItem)) return
        probe.report("reopenedPreviewMedia", true)
        console.log("##DONE##")
        stop()
      }
    }
  }
}
