pragma ComponentBehavior: Bound
import QtQuick
import Quickshell
import qs.features.apps.fileManager

Item {
  id: probe
  readonly property string fixture: Quickshell.env("VB_THUMB_FIXTURE")
  property int phase: 0
  property int workers: 0
  property int ticks: 0
  property string previous: ""
  // The zoom-1 decode the backend produced for this fixture. Cache entries are
  // named by a content fingerprint and edge bucket, not by the zoom index, so
  // the variant is identified by the path the request actually returned.
  property string cachedPath: ""
  property bool gap: false
  property bool cached: false

  function showsCachedVariant(source) {
    if (probe.cachedPath === "") return false
    return String(source).endsWith(probe.cachedPath.substring(probe.cachedPath.lastIndexOf("/") + 1))
  }

  function find(node, name) {
    if (!node) return null
    if (node.objectName === name) return node
    for (const child of node.children ?? []) {
      const match = find(child, name)
      if (match) return match
    }
    return null
  }

  Component.onCompleted: {
    FileManagerApp.setPref("view", "icons")
    FileManagerApp.setPref("zoom", 0)
    FileManagerApp.openPath(probe.fixture)
  }

  FrameAnimation {
    running: probe.phase >= 2 && probe.phase <= 4
    onTriggered: {
      const root = FileManagerApp.controller?.window?.window?.contentItem
      const image = probe.find(root, "fileManagerGridThumbnail")
      if (image && image.showPlaceholder) probe.gap = true
    }
  }

  Timer {
    interval: 25
    running: true
    repeat: true
    onTriggered: {
      if (++probe.ticks > 400) {
        console.log("##KV## failedPhase=" + probe.phase)
        console.log("##DONE##")
        stop()
        return
      }
      const fm = FileManagerApp.controller?.window
      if (!fm || fm.loading || fm.dir !== probe.fixture || fm.rows.length !== 1) return
      const image = probe.find(fm.window.contentItem, "fileManagerGridThumbnail")
      if (!image) return
      if (probe.phase === 0 && image.hasThumbnail && FileManagerBackend._thumbnailActive === 0) {
        probe.phase = 1
        probe.previous = String(image.source)
        probe.workers = FileManagerBackend._thumbnailWorkers
        FileManagerBackend.request("thumbnail", {
          path: probe.fixture + "/thumbnail.png", kind: "image", zoom: 1, edge: 132
        }, result => {
          probe.cachedPath = String(result.path ?? "")
          probe.cached = probe.cachedPath !== ""
          FileManagerBackend._thumbnailWorkers = 0
          FileManagerApp.setPref("zoom", 1)
          probe.phase = 2
          probe.ticks = 0
        })
      } else if (probe.phase === 2 && probe.ticks > 8) {
        console.log("##KV## previousRetained=" + (image.hasThumbnail && String(image.source) === probe.previous))
        console.log("##KV## cachedVariant=" + probe.cached)
        FileManagerBackend._thumbnailWorkers = probe.workers
        FileManagerBackend._pumpThumbnails()
        probe.phase = 3
      } else if (probe.phase === 3 && image.hasThumbnail
          && probe.showsCachedVariant(image.source)) {
        // Recreate the icon delegate with the native pool paused. The last
        // displayed size is available from the UI's bounded path cache.
        probe.phase = 5
        FileManagerBackend._thumbnailWorkers = 0
        FileManagerApp.setPref("view", "details")
        recreateTimer.start()
      } else if (probe.phase === 4 && image.hasThumbnail) {
        console.log("##KV## restoredFromCache=" + probe.showsCachedVariant(image.source))
        console.log("##KV## noPlaceholderFlash=" + !probe.gap)
        FileManagerBackend._thumbnailWorkers = probe.workers
        FileManagerBackend._pumpThumbnails()
        FileManagerApp.setPref("view", "details")
        probe.phase = 6
        probe.ticks = 0
      } else if (probe.phase === 6) {
        const rowImage = probe.find(fm.window.contentItem, "fileManagerRowThumbnail")
        if (rowImage && rowImage.hasThumbnail) {
          FileManagerApp.setPref("thumbnailDetails", false)
          probe.phase = 7
          probe.ticks = 0
        }
      } else if (probe.phase === 7 && probe.ticks > 5) {
        const rowImage = probe.find(fm.window.contentItem, "fileManagerRowThumbnail")
        console.log("##KV## detailsGateHidden=" + (!rowImage || rowImage.showPlaceholder))
        FileManagerApp.setPref("thumbnailDetails", true)
        probe.phase = 8
        probe.ticks = 0
      } else if (probe.phase === 8) {
        const rowImage = probe.find(fm.window.contentItem, "fileManagerRowThumbnail")
        if (rowImage && rowImage.hasThumbnail) {
          console.log("##KV## detailsGateRestored=true")
          console.log("##DONE##")
          stop()
        } else if (probe.ticks > 100) {
          console.log("##KV## detailsGateRestored=false")
          console.log("##DONE##")
          stop()
        }
      }
    }
  }

  Timer {
    id: recreateTimer
    interval: 120
    onTriggered: {
      FileManagerApp.setPref("view", "icons")
      probe.phase = 4
    }
  }
}
