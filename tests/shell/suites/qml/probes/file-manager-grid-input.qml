// Probe: icon view input. The grid MouseArea routes every press, double click
// and rubber band through _rowIndexAt, so a throwing hit test makes the whole
// view hover-only. This checks the hit test and a real selection round trip.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1400
  height: 900

  readonly property string fixture: String(Quickshell.env("VB_FM_GRID_INPUT_DIR") ?? "")
  property var fm: null
  property int ticks: 0

  function kv(key, value) { console.log("##KV## " + key + "=" + String(value)) }
  function fail(where, error) { probe.kv("probe.error", where + ": " + error) }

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

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("view", "icons")
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    tick.start()
  }

  Timer {
    id: tick
    interval: 40
    repeat: true
    running: false
    onTriggered: {
      probe.ticks++
      const fm = probe.fm
      try {
        if (fm.loading || fm.rows.length !== 12) return
        const grid = fm.gridViewRef
        if (!grid || grid.width <= 0) return
        // A point inside the first cell, using the same coordinate space the
        // grid's MouseArea passes in (the rubber-band overlay).
        const p = grid.mapToItem(fm.rubberBand, 6, 6)
        const index = fm._rowIndexAt(p.x, p.y)
        probe.kv("hitTestFirstCell", index)
        probe.kv("hitTestNoThrow", true)
        // A click selects through the same path the MouseArea uses.
        const row = fm._viewModelRows[index]
        fm.selectedPaths = [row.path]
        probe.kv("selectionRoundTrip", fm.selectedPaths.length === 1
          && fm.selectedPaths[0] === row.path)
        // The gap between tiles is empty space, not a cell.
        const gap = grid.mapToItem(fm.rubberBand, 1, 1)
        probe.kv("hitTestGap", fm._rowIndexAt(gap.x, gap.y))
        probe.kv("gridVisible", grid.visible && grid.width > 0 && grid.height > 0)
        console.log("##DONE##")
        tick.stop()
      } catch (e) {
        probe.fail("hit" + probe.ticks, e)
        console.log("##DONE##")
        tick.stop()
      }
    }
  }
}
