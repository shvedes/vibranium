// Probe: the top-bar path strip only shortens a path when the live strip
// width cannot hold it. A fixed segment count must not shorten it.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1400
  height: 900

  readonly property string shortPath: String(Quickshell.env("VB_FM_CRUMB_SHORT") ?? "")
  readonly property string longPath: String(Quickshell.env("VB_FM_CRUMB_LONG") ?? "")
  property var fm: null
  property int ticks: 0
  property int stage: 0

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

  function labels() {
    return (probe.fm.breadcrumbs || []).map(item => item.label).join(">")
  }

  function hasEllipsis() {
    return (probe.fm.breadcrumbs || []).some(item => item.ellipsis === true)
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("startupMode", "path")
    // Seven segments, all short: the whole path fits a normal window even
    // though there are more segments than the old fixed cutoff allowed.
    FileManagerApp.setPref("startupPath", probe.shortPath)
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.visible = true
    // A normal wide window: the fixture path (under the runner's
    // private tmp root) has more leading segments than a bare /tmp
    // path, and the contract under test is "fits a normal window",
    // so size the window explicitly like the other FM probes do.
    probe.fm.window.width = 1400
    tickTimer.start()
  }

  Timer {
    id: tickTimer
    interval: 50
    repeat: true
    running: false
    onTriggered: {
      probe.ticks++
      const fm = probe.fm
      const content = fm.window?.contentItem
      if (probe.stage === 0) {
        if (fm.loading || fm.dir !== probe.shortPath) return
        const row = probe.findNamed(content, "fileManagerCrumbRow")
        if (!row || row.implicitWidth <= 0 || fm._pathBarWidth <= 0) return
        probe.kv("segments", (fm.breadcrumbs || []).length)
        probe.kv("shortPathLabels", probe.labels())
        const expected = probe.shortPath.split("/").filter(part => part !== "").length + 1
        probe.kv("shortPathKeptWhole", !probe.hasEllipsis()
          && (fm.breadcrumbs || []).length === expected)
        probe.kv("stripWidths", Math.round(row.implicitWidth) + "/"
          + Math.round(fm._pathBarFullWidth) + "/" + Math.round(fm._pathBarWidth))
        probe.kv("fullPathFits", fm._pathBarFullWidth <= fm._pathBarWidth + 0.5)
        probe.kv("contentWidthIsLive", Math.abs(row.parent.parent.contentWidth
          - row.implicitWidth) < 0.5)
        // Keep the same depth but make every segment too long to fit.
        fm._navigate(probe.longPath, false)
        probe.stage = 1
        return
      }
      if (probe.stage === 1) {
        if (fm.loading || probe.ticks < 2) return
        probe.kv("longDir", fm.dir)
        probe.kv("longWidths", Math.round(fm._pathBarFullWidth) + "/"
          + Math.round(fm._pathBarWidth) + " n=" + (fm.breadcrumbs || []).length)
        probe.kv("longLabels", probe.labels())
        probe.kv("longPathCollapsed", probe.hasEllipsis()
          && (fm.breadcrumbs || []).length === 6
          && fm.breadcrumbs[1].label === "..."
          && fm.breadcrumbs[1].path === "")
        probe.kv("longPathTailKept", (fm.breadcrumbs || []).slice(-4)
          .every(item => item.label.length > 0))
        console.log("##DONE##")
        tickTimer.stop()
      }
    }
  }
}
