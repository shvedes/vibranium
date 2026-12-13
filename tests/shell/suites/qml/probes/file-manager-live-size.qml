pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  readonly property string directory: Quickshell.env("VB_FM_LIVE_SIZE_DIR")
  readonly property string path: probe.directory + "/growing.txt"
  readonly property var manager: FileManagerApp.controller?.window ?? null
  property int phase: 0
  property int generation: -1
  property int splitGeneration: -1
  property var selectedLabel: null

  function hasText(item, text) {
    if (!item?.visible) return false
    return item.text === text || item.children.some(child => probe.hasText(child, text))
  }

  function selectionLabel(item) {
    if (item.objectName === "fileManagerStatusSelectedLabel") return item
    for (const child of item.children) {
      const label = probe.selectionLabel(child)
      if (label) return label
    }
    return null
  }

  Component.onCompleted: {
    console.log("##KV## probe.error=")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("sortKey", "size")
    FileManagerApp.setPref("splitSortKey", "size")
    FileManagerApp.openPath(probe.directory)
  }

  Process {
    id: writer
    stdinEnabled: true
    command: ["bash", "-c",
      'exec 3>>"$1"; head -c 1024 /dev/zero >&3; read -r; head -c 3072 /dev/zero >&3; read -r',
      "live-size-writer", probe.path]
  }

  Timer {
    interval: 35
    repeat: true
    running: true
    onTriggered: {
      const fm = probe.manager
      if (!fm || fm.dir !== probe.directory || fm.loading || fm.rows.length !== 2) return
      if (probe.phase === 0) {
        fm._toggleSplitView()
        probe.phase++
        return
      }
      if (probe.phase === 1) {
        if (fm.splitLoading || fm.splitRows.length !== 2) return
        fm._selectSplitRow(probe.path)
        fm._selectIndex(0, 0, true)
        fm.activePane = "main"
        probe.selectedLabel = probe.selectionLabel(fm.window.contentItem)
        probe.generation = fm._loadGen
        probe.splitGeneration = fm._splitGen
        writer.running = true
        probe.phase++
        return
      }
      if (probe.phase === 2) {
        if (!probe.hasText(fm.listViewRef, "1.0 KiB")
            || !fm.selectedStatusText.includes("1,024 bytes") || fm.focusStats.bytes !== 3072) return
        writer.write("\n")
        probe.phase++
        return
      }
      if (!probe.hasText(fm.listViewRef, "4.0 KiB")
          || fm.splitRows[1]?.path !== probe.path || fm.splitRows[1]?.size !== 4096) return
      const mainUpdated = fm.rows[1]?.path === probe.path && fm.focusStats.bytes === 6144
        && fm.selectedStatusText.includes("4,096 bytes")
      console.log("##KV## selectionLabelStable=" + (probe.selectedLabel !== null
        && probe.selectionLabel(fm.window.contentItem) === probe.selectedLabel
        && probe.selectedLabel.text === "growing.txt"))
      fm.activePane = "split"
      const splitUpdated = fm.focusStats.bytes === 6144 && fm.selectedStatusText.includes("4,096 bytes")
      console.log("##KV## sizesUpdated=" + (mainUpdated && splitUpdated && writer.running))
      console.log("##KV## listingPreserved=" + (fm._loadGen === probe.generation
        && fm._splitGen === probe.splitGeneration))
      writer.write("\n")
      stop()
      console.log("##DONE##")
    }
  }
}
