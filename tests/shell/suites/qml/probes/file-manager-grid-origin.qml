pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe
  width: 1400
  height: 900

  readonly property string fixture: String(Quickshell.env("VB_FM_GRID_DIR") ?? "")
  property var fm: null
  property int phase: 0
  property int tick: 0

  function kv(key, value) { console.log("##KV## " + key + "=" + String(value)) }

  function painted(view) {
    if (!view) return -1
    let count = 0
    for (let x = 20; x < view.width; x += 120)
      for (let y = 20; y < view.height; y += 60)
        if (view.indexAt(x + view.contentX, y + view.contentY) >= 0) count++
    return count
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    kv("probe.error", "")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("view", "icons")
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    tickTimer.start()
  }

  Timer {
    id: tickTimer
    interval: 40
    repeat: true
    running: false
    onTriggered: {
      const fm = probe.fm
      const grid = fm.gridViewRef
      probe.tick++
      if (probe.phase === 0) {
        if (!grid || fm.loading || fm.rows.length < 2) return
        grid.contentY = grid.contentHeight - grid.height
        probe.phase = 1
        return
      }
      if (probe.phase === 1) {
        if (grid.contentY < grid.contentHeight - grid.height - 1) return
        kv("beforeRows", fm.rows.length)
        kv("beforeY", Math.round(grid.contentY))
        kv("beforeOrigin", Math.round(grid.originY))
        kv("beforePainted", probe.painted(grid))
        kv("beforePaintedPositive", probe.painted(grid) > 0)
        // Delete the first 1400 entries: the whole visible range sits after
        // the removal, which is what a watcher reload of a filtered listing
        // does to a scrolled-to-end view.
        const keep = fm.baseEntries.slice(-Math.min(200, fm.baseEntries.length))
        fm.baseEntries = keep
        fm.rows = keep
        fm._syncRows()
        fm._clampScroll()
        probe.phase = 2
        probe.tick = 0
        return
      }
      if (probe.phase === 2) {
        if (probe.tick < 3) return
        kv("afterRows", grid.count)
        kv("afterHeight", Math.round(grid.contentHeight))
        kv("afterOrigin", Math.round(grid.originY))
        kv("afterY", Math.round(grid.contentY))
        kv("afterPainted", probe.painted(grid))
        kv("afterStaysVisible", probe.painted(grid) > 0)
        kv("afterClampedInsideContent",
          Math.abs(grid.contentY - (grid.originY + grid.contentHeight - grid.height)) < 1.5)
        kv("afterOriginTracksItems", Math.round(grid.originY) > 0)
        kv("minY", Math.round(grid.originY))
        grid.contentY = 0
        probe.phase = 3
        probe.tick = 0
        return
      }
      if (probe.phase === 3) {
        if (probe.tick < 3) return
        kv("topOrigin", Math.round(grid.originY))
        kv("topY", Math.round(grid.contentY))
        kv("topPainted", probe.painted(grid))
        kv("topStaysVisible", probe.painted(grid) > 0)
        kv("topClampedToFirstItem", Math.abs(grid.contentY - grid.originY) < 1.5)
        kv("firstItemY", String(grid.itemAtIndex(0)?.y ?? "null"))
        console.log("##DONE##")
        tickTimer.stop()
      }
    }
  }
}
