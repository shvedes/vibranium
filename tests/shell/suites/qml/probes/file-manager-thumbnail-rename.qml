pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.fileManager

Item {
  id: probe

  readonly property string fixture: Quickshell.env("VB_FM_RENAME_DIR")
  readonly property string oldName: Quickshell.env("VB_FM_RENAME_OLD") || "thumbnail.png"
  readonly property string newName: Quickshell.env("VB_FM_RENAME_NEW") || "renamed.png"
  readonly property string target: Quickshell.env("VB_FM_RENAME_TARGET") || "fileManagerGridThumbnail"
  readonly property string view: Quickshell.env("VB_FM_RENAME_VIEW") || "icons"
  readonly property bool external: Quickshell.env("VB_FM_RENAME_EXTERNAL") === "1"
  property int phase: 0
  property int ticks: 0
  property string previous: ""

  function collect(node, name, out) {
    if (!node) return
    if (node.objectName === name) out.push(node)
    for (const child of node.children ?? []) collect(child, name, out)
  }

  function thumbnail(fm) {
    const images = []
    collect(fm.window.contentItem, probe.target, images)
    return images.find(image => image.contentKey !== ""
      && image.filePath.endsWith("/" + probe.newName)) ?? images[0] ?? null
  }

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  Component.onCompleted: {
    FileManagerApp.setPref("view", probe.view)
    FileManagerApp.setPref("preview", probe.target === "fileManagerPreviewThumbnail")
    FileManagerApp.setPref("thumbnailIcons", true)
    FileManagerApp.openPath(probe.fixture)
  }

  Timer {
    interval: 25
    running: true
    repeat: true
    onTriggered: {
      if (++probe.ticks > 400) {
        probe.report("renameCompleted", false)
        console.log("##DONE##")
        stop()
        return
      }
      const fm = FileManagerApp.controller?.window
      if (!fm || fm.loading || fm.dir !== probe.fixture || fm.rows.length === 0) return
      const selected = fm.rows.findIndex(row => row.name === probe.oldName)
      if (selected < 0 && probe.phase === 0) return
      const image = probe.thumbnail(fm)
      if (!image) return
      if (probe.phase === 0) {
        if (fm._selectedRows.length !== 1) {
          fm._selectIndex(selected, 0, true)
          return
        }
        if (!image.hasThumbnail || FileManagerBackend._thumbnailActive > 0) return
        probe.previous = String(image.source)
        probe.report("initialThumbnail", probe.previous)
        fm._selectIndex(0, 0, true)
        if (probe.external) {
          FileManagerBackend.request("rename", {
            path: fm.rows[selected].path, name: probe.newName
          }, result => probe.report("externalRename", result.entry?.path ?? ""),
             error => probe.report("externalRename", error.message ?? "failed"))
        } else {
          fm._renameSelection()
          fm.renameDraft = probe.newName
          fm._commitRename()
        }
        probe.phase = 1
        probe.ticks = 0
        return
      }
      if (probe.phase === 1) {
        const renamed = fm.rows.find(row => row.name === probe.newName)
        if (renamed === undefined) return
        probe.report("renamedPath", renamed.path)
        if (image.hasThumbnail && String(image.source) !== probe.previous) {
          probe.report("regenerated", true)
          probe.report("newThumbnail", String(image.source))
          console.log("##DONE##")
          stop()
        } else if (probe.ticks > 160) {
          probe.report("regenerated", false)
          probe.report("staleThumbnail", String(image.source))
          probe.report("contentKey", image.contentKey)
          probe.report("requestKey", image.requestKey)
          probe.report("settledRequest", image._settledRequest)
          probe.report("hasJob", image._job !== null)
          probe.report("imagePaused", image.paused)
          probe.report("imageActive", image.active)
          probe.report("thumbJobs", FileManagerBackend._thumbnailJobs.size)
          probe.report("thumbActive", FileManagerBackend._thumbnailActive)
          probe.report("thumbWorkers", FileManagerBackend._thumbnailWorkers)
          console.log("##DONE##")
          stop()
        }
      }
    }
  }
}
