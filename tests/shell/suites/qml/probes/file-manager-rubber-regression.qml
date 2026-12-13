// Probe: rubber-band drags must publish identities, not only display paths.
//
// This drives the same _rubberBegin/_rubberMove entry points used by the
// pointer handler against real views. It checks the authoritative selectedKeys
// and the delegate selection lookup, in both drag directions, every view mode,
// and both panes.
pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  width: 1400
  height: 900

  readonly property string fixture: String(Quickshell.env("VB_FM_RUBBER_DIR") ?? "")
  property var fm: null
  property int tick: 0
  property int phase: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  function findNamed(node, name) {
    if (node === null || node === undefined) return null
    if (node.objectName === name) return node
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i) {
      const hit = probe.findNamed(children[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function drag(band, view, x1, y1, x2, y2, split) {
    const a = view.mapToItem(band, x1, y1)
    const b = view.mapToItem(band, x2, y2)
    if (split) {
      probe.fm._splitRubberBegin(a.x, a.y)
      probe.fm._splitRubberMove(b.x, b.y)
      probe.fm._splitRubberEnd()
    } else {
      probe.fm._rubberBegin(a.x, a.y)
      probe.fm._rubberMove(b.x, b.y)
      probe.fm._rubberEnd()
    }
  }

  function identity(row) {
    return String(row?.pathKey ?? row?.key ?? row?.path ?? "")
  }

  function selectedRows(split) {
    const rows = split ? probe.fm.splitRows : probe.fm.rows
    const lookup = split ? probe.fm._splitSelectedLookup : probe.fm._selectedLookup
    const keys = split ? probe.fm.splitSelectedKeys : probe.fm.selectedKeys
    const paths = split ? probe.fm.splitSelectedPaths : probe.fm.selectedPaths
    let highlighted = 0
    for (let i = 0; i < rows.length; i++) {
      if (lookup[probe.identity(rows[i])] === true) highlighted++
    }
    return { keys: keys, paths: paths, highlighted: highlighted }
  }

  function checkMainDetails() {
    const band = probe.findNamed(probe.fm.window.contentItem, "fileManagerRubberBand")
    const view = probe.findNamed(probe.fm.window.contentItem, "fileManagerList")
    if (!band || !view || probe.fm.rows.length < 3) return false
    probe.drag(band, view, 20, 4, 20, probe.fm.rowHeight * 2 - 4, false)
    const down = probe.selectedRows(false)
    probe.kv("detailsDownKeys", down.keys.length)
    probe.kv("detailsDownIdentity", down.keys.length === 2
      && down.keys[0] === probe.identity(probe.fm.rows[0])
      && down.keys[1] === probe.identity(probe.fm.rows[1]))
    probe.kv("detailsDownHighlighted", down.highlighted)
    probe.drag(band, view, 20, probe.fm.rowHeight * 2 - 4, 20, 4, false)
    const up = probe.selectedRows(false)
    probe.kv("detailsUpIdentity", up.keys.length === 2
      && up.keys[0] === probe.identity(probe.fm.rows[0])
      && up.keys[1] === probe.identity(probe.fm.rows[1]))
    probe.kv("detailsUpHighlighted", up.highlighted)
    view.contentY = probe.fm.rowHeight * 3
    probe.drag(band, view, 20, 4, 20, probe.fm.rowHeight * 1.5, false)
    const scrolled = probe.selectedRows(false)
    probe.kv("detailsScrolledIdentity", scrolled.keys.length === 2
      && scrolled.keys[0] === probe.identity(probe.fm.rows[3])
      && scrolled.keys[1] === probe.identity(probe.fm.rows[4]))
    probe.kv("detailsScrolledHighlighted", scrolled.highlighted)
    view.contentY = 0
    return true
  }

  function checkMainList() {
    const band = probe.findNamed(probe.fm.window.contentItem, "fileManagerRubberBand")
    const view = probe.findNamed(probe.fm.window.contentItem, "fileManagerCompactList")
    if (!band || !view || probe.fm.rows.length < 3) return false
    probe.drag(band, view, 20, 4, 20, probe.fm.rowHeight * 2 - 4, false)
    const result = probe.selectedRows(false)
    probe.kv("listKeys", result.keys.length)
    probe.kv("listIdentity", result.keys.length === 2
      && result.keys[0] === probe.identity(probe.fm.rows[0])
      && result.keys[1] === probe.identity(probe.fm.rows[1]))
    probe.kv("listHighlighted", result.highlighted)
    return true
  }

  function checkMainIcons() {
    const band = probe.findNamed(probe.fm.window.contentItem, "fileManagerRubberBand")
    const view = probe.findNamed(probe.fm.window.contentItem, "fileManagerGrid")
    if (!band || !view || probe.fm.rows.length < 3) return false
    probe.drag(band, view, 8, 8, probe.fm.cellWidth + 8, probe.fm.cellHeight - 8, false)
    const result = probe.selectedRows(false)
    probe.kv("iconsKeys", result.keys.length)
    probe.kv("iconsIdentity", result.keys.length >= 2
      && result.keys[0] === probe.identity(probe.fm.rows[0])
      && result.keys[1] === probe.identity(probe.fm.rows[1]))
    probe.kv("iconsHighlighted", result.highlighted)
    return true
  }

  function checkSplitDetails() {
    const band = probe.findNamed(probe.fm.window.contentItem, "fileManagerSplitRubberBand")
    const view = probe.findNamed(probe.fm.window.contentItem, "fileManagerSplitList")
    if (!band || !view || probe.fm.splitRows.length < 3) return false
    probe.drag(band, view, 20, 4, 20, probe.fm.splitRowHeight * 2 - 4, true)
    const result = probe.selectedRows(true)
    probe.kv("splitDetailsKeys", result.keys.length)
    probe.kv("splitDetailsIdentity", result.keys.length === 2
      && result.keys[0] === probe.identity(probe.fm.splitRows[0])
      && result.keys[1] === probe.identity(probe.fm.splitRows[1]))
    probe.kv("splitDetailsHighlighted", result.highlighted)
    return true
  }

  function checkSplitList() {
    const band = probe.findNamed(probe.fm.window.contentItem, "fileManagerSplitRubberBand")
    const view = probe.findNamed(probe.fm.window.contentItem, "fileManagerSplitCompactList")
    if (!band || !view || probe.fm.splitRows.length < 3) return false
    probe.drag(band, view, 20, 4, 20, probe.fm.splitRowHeight * 2 - 4, true)
    const result = probe.selectedRows(true)
    probe.kv("splitListKeys", result.keys.length)
    probe.kv("splitListIdentity", result.keys.length === 2
      && result.keys[0] === probe.identity(probe.fm.splitRows[0])
      && result.keys[1] === probe.identity(probe.fm.splitRows[1]))
    probe.kv("splitListHighlighted", result.highlighted)
    return true
  }

  function checkSplitIcons() {
    const band = probe.findNamed(probe.fm.window.contentItem, "fileManagerSplitRubberBand")
    const view = probe.findNamed(probe.fm.window.contentItem, "fileManagerSplitGrid")
    if (!band || !view || probe.fm.splitRows.length < 3) return false
    probe.drag(band, view, 8, 8, probe.fm.splitCellWidth + 8,
      probe.fm.splitCellHeight - 8, true)
    const result = probe.selectedRows(true)
    probe.kv("splitIconsKeys", result.keys.length)
    probe.kv("splitIconsIdentity", result.keys.length >= 2
      && result.keys[0] === probe.identity(probe.fm.splitRows[0])
      && result.keys[1] === probe.identity(probe.fm.splitRows[1]))
    probe.kv("splitIconsHighlighted", result.highlighted)
    return true
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    kv("error", "")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("splitOpen", false)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.width = 1400
    probe.fm.window.height = 900
    probe.fm.window.visible = true
  }

  Timer {
    interval: 60
    repeat: true
    running: true
    onTriggered: {
      const fm = probe.fm
      if (fm === null) return
      probe.tick++
      if (probe.phase === 0) {
        if (fm.loading || fm.rows.length < 3) return
        if (!probe.checkMainDetails()) return
        FileManagerApp.setPref("view", "list")
        probe.phase = 1
        probe.tick = 0
        return
      }
      if (probe.phase === 1) {
        if (probe.tick < 2 || fm.mainViewMode !== "list") return
        if (!probe.checkMainList()) return
        FileManagerApp.setPref("view", "icons")
        probe.phase = 2
        probe.tick = 0
        return
      }
      if (probe.phase === 2) {
        if (probe.tick < 2 || fm.mainViewMode !== "icons") return
        if (!probe.checkMainIcons()) return
        FileManagerApp.setPref("splitOpen", true)
        FileManagerApp.setPref("splitView", "details")
        fm._ensureSplitView()
        probe.phase = 3
        probe.tick = 0
        return
      }
      if (probe.phase === 3) {
        if (probe.tick < 3 || !fm.splitOpen || fm.splitRows.length < 3) return
        if (!probe.checkSplitDetails()) return
        FileManagerApp.setPref("splitView", "list")
        probe.phase = 4
        probe.tick = 0
        return
      }
      if (probe.phase === 4) {
        if (probe.tick < 2 || fm.splitViewMode !== "list") return
        if (!probe.checkSplitList()) return
        FileManagerApp.setPref("splitView", "icons")
        probe.phase = 5
        probe.tick = 0
        return
      }
      if (probe.phase === 5) {
        if (probe.tick < 2 || fm.splitViewMode !== "icons") return
        probe.checkSplitIcons()
        probe.kv("rubberDone", true)
        stop()
        console.log("##DONE##")
      }
    }
  }
}
