// Probe: the File Manager tab strip's geometry while its structure changes.
// Every value is read from the live delegates on intermediate frames, so a
// chip that snaps, a neighbour that overlaps, or a strip that stops following
// the pane width shows up as a failed assertion rather than a final state.
import QtQuick
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1180
  height: 760

  property var fm: null
  property int ticks: 0
  property int phase: 0
  property var addFrames: []
  property var closeFrames: []
  property var rapidFrames: []
  property var resizeFrames: []
  property real restWidth: -1
  property real closedRestWidth: -1
  property real closeStartTotal: -1
  property real preSplitWidth: -1

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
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

  function fail(where, error) {
    probe.kv("probe.error", where + ": " + (error && error.message ? error.message : error))
  }

  function content() {
    return probe.fm?.window?.contentItem
  }

  function stripItem() {
    return probe.findNamed(probe.content(), "fileManagerTabs")
  }

  // Chips in visual order, with their live geometry in scene coordinates.
  function chipRows() {
    const root = probe.content()
    return probe.findAllNamed(root, "fileManagerTabChip").map(chip => {
      const p = chip.mapToItem(root, 0, 0)
      return { x: Math.round(p.x * 100) / 100, w: Math.round(chip.width * 100) / 100 }
    }).sort((a, b) => a.x - b.x)
  }

  function totalWidth(rows) {
    return rows.reduce((sum, row) => sum + row.w, 0)
  }

  function contiguous(rows) {
    for (let i = 0; i < rows.length - 1; i++) {
      if (Math.abs(rows[i].x + rows[i].w - rows[i + 1].x) > 1) return false
    }
    return true
  }

  function equalWidths(rows) {
    if (rows.length === 0) return false
    return rows.every(row => Math.abs(row.w - rows[0].w) < 0.5)
  }

  function everyFrame(frames, predicate) {
    return frames.length > 0 && frames.every(predicate)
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
      probe.fm.dir = "/tmp"
      probe.fm.loading = false
      probe.fm.baseEntries = []
      probe.fm._rebuild()
      probe.fm.window.visible = true
    } catch (e) {
      probe.fail("construct", e)
      console.log("##DONE##")
      return
    }
    tickTimer.start()
  }

  Timer {
    id: tickTimer
    interval: 20
    repeat: true
    running: false

    onTriggered: {
      probe.ticks++
      try {
        const fm = probe.fm
        const strip = probe.stripItem()
        if (probe.phase === 0) {
          // The window creates its implicit tab once it is shown; the probe
          // seeds the second one so the strip has a visible share to split.
          if (probe.ticks === 1) FileManagerApp.setPref("splitOpen", false)
          if (fm.tabs.length === 0) fm._syncTabLocation()
          if (fm.tabs.length === 1) fm._newTab("/tmp", false)
          fm.tabsShown = true
          if (probe.ticks < 2 || strip === null || strip.width < 100) return
          probe.phase = 1
          probe.ticks = 0
          return
        }
        if (probe.phase === 1) {
          if (strip === null) return
          const rows = probe.chipRows()
          if (rows.length !== 2) return
          probe.restWidth = (strip.width - probe.findNamed(probe.content(),
            "fileManagerTabAdd").width) / 2
          fm._newTab("/tmp", true)
          probe.addFrames = []
          probe.phase = 2
          probe.ticks = 0
          return
        }
        if (probe.phase === 2) {
          const rows = probe.chipRows()
          if (rows.length === 3) probe.addFrames.push(rows)
          if (probe.ticks < 12) return
          // The newest chip is the rightmost one; it must grow from a partial
          // width while its neighbours give the space up, on the same frames.
          probe.kv("tabMotionGrewMid", probe.addFrames.some(rows =>
            rows.length === 3 && rows[2].w > 0.5 && rows[2].w < probe.restWidth - 1))
          probe.kv("tabMotionOthersShrankMid", probe.addFrames.some(rows =>
            rows.length === 3 && rows[2].w > 0.5 && rows[2].w < probe.restWidth - 1
              && rows[0].w < probe.restWidth - 1))
          probe.kv("tabMotionContiguous", probe.everyFrame(probe.addFrames, rows =>
            probe.contiguous(rows)
              && probe.totalWidth(rows) <= rows.length * probe.restWidth + 1))
          const settleShare = Math.max(96,
            (strip.width - probe.findNamed(probe.content(), "fileManagerTabAdd").width) / 3)
          probe.kv("tabMotionSettledEqual",
            probe.equalWidths(probe.chipRows())
              && Math.abs(probe.chipRows()[0].w - settleShare) < 1)
          fm.tabs = fm.tabs.slice(0, 2)
          fm.activeTabId = fm.tabs[0].id
          probe.closeStartTotal = probe.totalWidth(probe.chipRows())
          probe.closeFrames = []
          probe.phase = 3
          probe.ticks = 0
          return
        }
        if (probe.phase === 3) {
          const rows = probe.chipRows()
          if (rows.length === 2) probe.closeFrames.push(rows)
          if (probe.ticks < 12) return
          const resting = probe.chipRows()
          probe.closedRestWidth = resting.length > 0 ? resting[0].w : -1
          // Closing holds the removed chip's width as a reserve that collapses:
          // the remaining chips are narrower than their final share on a frame
          // in between, and the strip never overflows its pane.
          probe.kv("tabCloseShrankMid", probe.closeFrames.some(rows =>
            rows.length === 2 && rows[0].w < probe.closedRestWidth - 1))
          probe.kv("tabCloseReserveCollapsed",
            probe.everyFrame(probe.closeFrames, rows =>
              probe.contiguous(rows)
                && probe.totalWidth(rows) <= rows.length * probe.restWidth + 1)
              && probe.equalWidths(resting)
              && probe.closeFrames.length > 1
              && Math.abs(probe.closeFrames[0][0].w
                - probe.closeFrames[probe.closeFrames.length - 1][0].w) > 0.5)
          // Create three tabs in one frame, close two in the next, switch and
          // resize while the widths are still moving.
          fm._newTab("/tmp", false)
          fm._newTab("/tmp", false)
          fm._newTab("/tmp", false)
          probe.rapidFrames = []
          probe.phase = 4
          probe.ticks = 0
          return
        }
        if (probe.phase === 4) {
          const rows = probe.chipRows()
          if (rows.length > 1) probe.rapidFrames.push(rows)
          if (probe.ticks === 2) {
            fm.tabs = fm.tabs.slice(0, fm.tabs.length - 1)
            fm._activateTab(fm.tabs[0].id)
            fm.tabs = fm.tabs.slice(0, fm.tabs.length - 1)
          }
          if (probe.ticks < 16) return
          probe.kv("rapidTabLayout",
            probe.everyFrame(probe.rapidFrames, rows =>
              probe.contiguous(rows) && rows.every(row => row.w >= 0))
              && probe.equalWidths(probe.chipRows())
              && probe.chipRows().length === 3)
          // Opening Split View animates the left pane narrower; the chips must
          // stay contiguous and attached to that live width on every frame.
          fm._newTab("/tmp", true)
          fm.dir = "/tmp"
          probe.preSplitWidth = strip.width
          probe.kv("resizeSplitBefore", fm.splitOpen + "|" + fm.dir)
          fm._toggleSplitView()
          probe.resizeFrames = []
          probe.phase = 5
          probe.ticks = 0
          return
        }
        if (probe.phase === 5) {
          const rows = probe.chipRows()
          if (rows.length > 0) probe.resizeFrames.push({
            rows: rows, strip: strip ? Math.round(strip.width * 100) / 100 : -1 })
          if (probe.ticks < 24) return
          probe.kv("resizeSplitOpened", fm.splitOpen)
          probe.kv("resizeTabLayout",
            probe.resizeFrames.length > 2
              && probe.everyFrame(probe.resizeFrames, frame =>
                probe.contiguous(frame.rows)
                  && probe.totalWidth(frame.rows)
                    <= Math.max(frame.strip, frame.rows.length * 96) + 1)
              && probe.preSplitWidth - strip.width > 20
              && probe.everyFrame(probe.resizeFrames.slice(-3), frame =>
                Math.abs(frame.strip - strip.width) < 1))
          console.log("##DONE##")
          tickTimer.stop()
        }
      } catch (e) {
        probe.fail("tick" + probe.ticks, e)
        console.log("##DONE##")
        tickTimer.stop()
      }
    }
  }
}
