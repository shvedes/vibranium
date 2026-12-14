// Probe: a huge conventional List. The grid scrolls horizontally in columns,
// so both edges must stay inside contentX/contentY even after reveal, direct
// writes and a viewport resize. The suite creates VB_FM_SCROLL_DIR with 2400
// files.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string fixture: String(Quickshell.env("VB_FM_SCROLL_DIR") ?? "")
  property var fm: null
  property var view: null
  property int phase: 0
  property int ticks: 0
  property real scrollMid: 0
  property real scrollBefore: 0
  property int homeWait: 0
  property int endWait: 0
  property int pageWait: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function findNamed(node, name) {
    if (!node) return null
    if (node.objectName === name) return node
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findNamed(kids[i], name)
      if (hit) return hit
    }
    return null
  }

  function inBounds() {
    const v = probe.view
    if (!v) return false
    const maxX = Math.max(0, v.contentWidth - v.width)
    const maxY = Math.max(0, v.contentHeight - v.height)
    return v.contentX >= -0.5 && v.contentX <= maxX + 0.5
      && v.contentY >= -0.5 && v.contentY <= maxY + 0.5
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.visible = true
      probe.fm._navigate(probe.fixture + "/huge", false)
      probe.kv("constructed", probe.fm !== null)
    } catch (e) {
      probe.kv("probe.error", "construct: " + e)
      console.log("##DONE##")
      return
    }
    stateTimer.start()
  }

  Timer {
    id: stateTimer
    interval: 130
    repeat: true
    running: false

    onTriggered: {
      const fm = probe.fm
      try {
        if (!fm) return
        if (++probe.ticks > 180) {
          probe.kv("probe.error", "timeout in phase " + probe.phase)
          console.log("##DONE##")
          stateTimer.stop()
          return
        }
        const content = fm.window.contentItem
        if (probe.phase === 0) {
          if (fm.loading || fm.dir !== probe.fixture + "/huge"
              || fm.rows.length < 2000) return
          FileManagerApp.setPref("view", "list")
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          probe.view = probe.findNamed(content, "fileManagerCompactList")
          if (!probe.view || !probe.view.visible || probe.view.count < 2000) return
          probe.kv("rowCount", fm.rows.length)
          probe.kv("initialBounds", probe.inBounds())
          probe.kv("listFitsHeight", probe.view.contentHeight
            <= probe.view.height + 0.5)

          // A direct overshoot at either edge is what a stale animation
          // target or a layout change leaves behind. Both must recover.
          probe.view.contentX = -80
          probe.kv("startClamped", probe.inBounds())
          const maxX = Math.max(0, probe.view.contentWidth - probe.view.width)
          probe.view.contentX = maxX + 80
          probe.kv("endClamped", probe.inBounds())
          probe.view.contentX = 0

          // Revealing the last row walks the grid to the final column.
          fm._selectIndex(fm.rows.length - 1, 0, false)
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          probe.kv("lastRevealBounds", probe.inBounds())
          const maxX = Math.max(0, probe.view.contentWidth - probe.view.width)
          probe.kv("lastRevealAtEnd", maxX <= 0
            || Math.abs(probe.view.contentX - maxX) < 1.5)
          fm._selectIndex(0, 0, false)
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          probe.kv("firstRevealBounds", probe.inBounds())
          probe.kv("firstRevealAtStart", Math.abs(probe.view.contentX) < 1.5)
          // Shrinking the height gives the grid fewer rows per column, so it
          // reflows into more columns while the old end offset is still held.
          probe.fm.window.height = 430
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          probe.kv("resizeBounds", probe.inBounds())
          const maxX = Math.max(0, probe.view.contentWidth - probe.view.width)
          probe.kv("resizeRecovered", probe.view.contentX >= 0
            && probe.view.contentX <= maxX + 0.5)
          probe.view.contentX = maxX
          probe.fm.window.height = 760
          probe.phase = 5
          return
        }
        if (probe.phase === 5) {
          probe.kv("growBounds", probe.inBounds())
          FileManagerApp.setPref("view", "icons")
          probe.fm.window.width = probe.fm.window.width + 7
          probe.phase = 6
          return
        }
        if (probe.phase === 6) {
          const grid = probe.findNamed(content, "fileManagerGrid")
          const band = probe.findNamed(content, "fileManagerRubberBand")
          if (!grid || !grid.visible || !band || grid.count < 2000) return
          const columns = Math.max(1, Math.floor(grid.width / fm.cellWidth))
          const gutter = grid.width - columns * fm.cellWidth
          probe.kv("gridGutter", gutter > 2)
          if (gutter > 2) {
            // The local point just past the last column is inside the viewport
            // but belongs to no cell. It must not wrap to the next row.
            const localX = columns * fm.cellWidth + 2
            const rowPoint = grid.mapToItem(band, localX, fm.cellHeight / 2)
            probe.kv("blankGutterRejected", fm._rowIndexAt(rowPoint.x, rowPoint.y) === -1)
            const cellPoint = grid.mapToItem(band, fm.cellWidth / 2, fm.cellHeight / 2)
            probe.kv("occupiedCellAccepted", fm._rowIndexAt(cellPoint.x, cellPoint.y) === 0)
          } else {
            probe.kv("blankGutterRejected", false)
            probe.kv("occupiedCellAccepted", false)
          }
          // Home/End and Page Up/Page Down animate the focused view. Each
          // key gets its own tick so the scroll can settle before the next
          // assertion; the immediate sample proves it did not jump.
          const maxY = Math.max(0, grid.contentHeight - grid.height)
          grid.contentY = maxY / 2
          probe.scrollMid = grid.contentY
          probe.scrollBefore = grid.contentY
          const pageUp = { key: Qt.Key_PageUp, modifiers: 0, accepted: false }
          fm._keyPressed(pageUp)
          probe.kv("pageUpAccepted", pageUp.accepted)
          probe.kv("pageUpDeferred", Math.abs(grid.contentY - probe.scrollBefore) < 0.5)
          probe.pageWait = 0
          probe.phase = 7
          return
        }
        if (probe.phase === 7) {
          const grid = probe.findNamed(content, "fileManagerGrid")
          // The scroll is an animation, not a jump. Sampling one fixed tick
          // made this assertion depend on how fast the host ran the frame
          // clock; wait for the movement (bounded) and fail only if it never
          // arrives.
          if (Math.abs(grid.contentY - probe.scrollMid) < 0.5) {
            if (++probe.pageWait <= 30) return
          }
          probe.kv("pageUpScrolls", grid.contentY < probe.scrollMid
            && grid.contentY >= -0.5)
          probe.scrollBefore = grid.contentY
          const pageDown = { key: Qt.Key_PageDown, modifiers: 0, accepted: false }
          fm._keyPressed(pageDown)
          probe.kv("pageDownAccepted", pageDown.accepted)
          probe.pageWait = 0
          probe.phase = 8
          return
        }
        if (probe.phase === 8) {
          const grid = probe.findNamed(content, "fileManagerGrid")
          // Same bounded wait as Page Up above: the scroll is an animation,
          // so one fixed tick can read contentY before it has moved.
          if (grid.contentY <= probe.scrollBefore + 0.5) {
            if (++probe.pageWait <= 30) return
          }
          probe.kv("pageDownScrolls", grid.contentY > probe.scrollBefore + 0.5)
          const home = { key: Qt.Key_Home, modifiers: 0, accepted: false }
          fm._keyPressed(home)
          probe.kv("homeAccepted", home.accepted)
          probe.phase = 9
          return
        }
        if (probe.phase === 9) {
          const grid = probe.findNamed(content, "fileManagerGrid")
          // The timer can fire just before the 120ms animation finishes; give
          // the settled value a couple of ticks instead of racing the clock.
          if (grid.contentY > 0.5 && probe.homeWait < 8) {
            probe.homeWait++
            return
          }
          probe.kv("homeScrollsTop", grid.contentY <= 0.5)
          const maxY = Math.max(0, grid.contentHeight - grid.height)
          grid.contentY = maxY / 2
          const end = { key: Qt.Key_End, modifiers: 0, accepted: false }
          fm._keyPressed(end)
          probe.kv("endAccepted", end.accepted)
          probe.phase = 10
          return
        }
        if (probe.phase === 10) {
          const grid = probe.findNamed(content, "fileManagerGrid")
          const maxY = Math.max(0, grid.contentHeight - grid.height)
          if (grid.contentY < maxY - 1 && probe.endWait < 8) {
            probe.endWait++
            return
          }
          probe.kv("endScrollsBottom", grid.contentY >= maxY - 1)
          probe.kv("probe.error", "")
          console.log("##DONE##")
          stateTimer.stop()
        }
      } catch (e) {
        probe.kv("probe.error", "phase " + probe.phase + ": "
          + (e && e.message ? e.message : e))
        console.log("##DONE##")
        stateTimer.stop()
      }
    }
  }
}
