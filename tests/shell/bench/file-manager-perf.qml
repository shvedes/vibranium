// Offscreen listing, selection, scrolling and watcher timings.
// Run with tests/shell/bench/file-manager-perf.sh.
pragma ComponentBehavior: Bound
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  readonly property string dir: Quickshell.env("VB_FM_BIG_DIR")
  readonly property int want: Number(Quickshell.env("VB_FM_BIG_COUNT"))
  property var fm: null
  property int phase: 0
  property bool firstRowsReported: false
  property real t0: 0
  property int removed: 0
  property int inserted: 0
  property int removeOps: 0
  property int insertOps: 0
  property int rowAssigns: 0
  property string newName: ""
  property int assignsBefore: 0
  property int removedBefore: 0
  function report(k, v) { console.log("##KV## " + k + "=" + v) }
  Component { id: fmComp; FileManagerWindow {} }
  Component.onCompleted: {
    MotionPolicy.debugForceOn = false
    FileManagerApp.setPref("view", Quickshell.env("VB_FM_VIEW") || "details")
    FileManagerApp.setPref("sortKey", Quickshell.env("VB_FM_SORT") || "name")
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    probe.fm.viewModel.rowsRemoved.connect((parent, first, last) => { probe.removed += last - first + 1; probe.removeOps++ })
    probe.fm.viewModel.rowsInserted.connect((parent, first, last) => { probe.inserted += last - first + 1; probe.insertOps++ })
    probe.fm.rowsChanged.connect(() => probe.rowAssigns++)
    probe.t0 = Date.now()
    probe.fm._navigate(probe.dir, false)
  }
  function findNamed(item, name) {
    if (!item) return null
    if (item.objectName === name) return item
    const c = item.children ?? []
    for (let i = 0; i < c.length; ++i) { const h = probe.findNamed(c[i], name); if (h) return h }
    return null
  }
  function bench(name, n, fn) {
    const s = Date.now()
    for (let i = 0; i < n; i++) fn(i)
    probe.report(name, ((Date.now() - s) / n).toFixed(3))
  }
  Timer {
    interval: 5
    repeat: true
    running: true
    onTriggered: {
      const fm = probe.fm
      if (!fm) return
      if (probe.phase === 0) {
        if (fm.rows.length > 0 && !probe.firstRowsReported) {
          probe.report("firstRowsMs", Date.now() - probe.t0)
          probe.firstRowsReported = true
        }
        if (fm.loading || fm.rows.length < probe.want) return
        probe.report("loadMs", Date.now() - probe.t0)
        probe.report("modelRemoved", probe.removed + "/" + probe.removeOps)
        probe.report("modelInserted", probe.inserted + "/" + probe.insertOps)
        probe.report("rowsAssignments", probe.rowAssigns)
        probe.report("paged", fm._page.cursor !== "")
        probe.phase = 1
        return
      }
      if (probe.phase === 1) {
        const n = fm.rows.length
        probe.bench("clickMs", 200, i => fm._selectIndex((i * 97) % n, 0, true))
        probe.bench("ctrlClickMs", 100, i => fm._selectIndex((i * 131) % n, Qt.ControlModifier, true))
        fm._selectIndex(0, 0, true)
        probe.bench("shiftAllMs", 5, i => fm._selectIndex(n - 1 - i, Qt.ShiftModifier, true))
        probe.bench("selectAllMs", 5, i => fm._selectAll())
        probe.bench("clearMs", 5, i => { fm._clearSelection(); fm._selectAll() })
        fm._clearSelection()
        const rows = fm.rows
        probe.bench("assignKeysFirstMs", 200, i => { const r = rows[(i*97)%n]; const k = fm._rowIdentity(r); fm.selectedKeys=[k]; fm.selectedPaths=[r.path]; fm.selectedPath=r.path; fm.selectedKey=k })
        probe.bench("keysOnlyMs", 200, i => { const r = rows[(i*97)%n]; fm.selectedKeys=[fm._rowIdentity(r)] })
        probe.bench("selectedKeyOnlyMs", 200, i => { const r = rows[(i*97)%n]; fm.selectedKey=fm._rowIdentity(r) })
        probe.bench("selectedPathOnlyMs", 200, i => { const r = rows[(i*97)%n]; fm.selectedPath=r.path })
        probe.bench("anchorOnlyMs", 200, i => { fm.anchorIndex=(i*97)%n })
        probe.bench("scanRowsMs", 200, i => { const w=fm._rowIdentity(rows[(i*97)%n]); for (let j=0;j<rows.length;j++) if (fm._rowIdentity(rows[j])===w) break })
        probe.bench("revealMs", 200, i => fm._reveal((i*97)%n))
        probe.bench("keyDownMs", 200, i => fm._keyPressed({ key: Qt.Key_Down, modifiers: 0, accepted: false }))
        const view = Quickshell.env("VB_FM_VIEW")
        const objectName = view === "icons" ? "fileManagerGrid"
          : view === "list" ? "fileManagerCompactList" : "fileManagerList"
        const lv = probe.findNamed(fm.window.contentItem, objectName)
        if (lv) {
          probe.bench("pageScrollMs", 100, i => {
            if (view === "list") lv.contentX = (i + 1) * lv.width * 1.01
            else lv.contentY = (i + 1) * lv.height * 1.01
            lv.forceLayout()
          })
          probe.report("liveDelegates", lv.contentItem.children.length)
        } else probe.report("pageScrollMs", "no-list")
        probe.phase = 2
        probe.newName = "aa-new-" + Date.now()
        probe.t0 = Date.now()
        probe.assignsBefore = probe.rowAssigns
        probe.removedBefore = probe.removed
        Quickshell.execDetached(["touch", probe.dir + "/" + probe.newName])
        return
      }
      if (probe.phase === 2) {
        const rows = fm.rows
        for (let i = 0; i < rows.length; i++) {
          if (rows[i].name === probe.newName) {
            probe.report("createVisibleMs", Date.now() - probe.t0)
            probe.report("createRowAssignments", probe.rowAssigns - probe.assignsBefore)
            probe.report("createModelRemoved", probe.removed - probe.removedBefore)
            console.log("##DONE##")
            stop()
            return
          }
        }
        if (Date.now() - probe.t0 > 10000) {
          console.log("##ERROR## The watcher did not publish the new file")
          console.log("##DONE##")
          stop()
        }
      }
    }
  }
}
