// Probe: the conventional List view (small icon + name, columns filled top to
// bottom, horizontal overflow), file:// path entry and the split-tab listing
// cache. The shell test suite creates VB_FM_LIST_DIR with 120 files in a/ and
// b/, and a folder named "with space" in a/.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string fixture: String(Quickshell.env("VB_FM_LIST_DIR") ?? "")
  property var fm: null
  property int phase: 0
  property int ticks: 0
  property string splitTabA: ""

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

  function findAllNamed(node, name, out) {
    const found = out || []
    if (!node) return found
    if (node.objectName === name) found.push(node)
    const kids = node.children || []
    for (let i = 0; i < kids.length; i++) probe.findAllNamed(kids[i], name, found)
    return found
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
      probe.fm._navigate(probe.fixture + "/a", false)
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
        if (++probe.ticks > 160) {
          probe.kv("probe.error", "timeout in phase " + probe.phase)
          console.log("##DONE##")
          stateTimer.stop()
          return
        }
        const content = fm.window.contentItem
        if (probe.phase === 0) {
          if (fm.loading || fm.dir !== probe.fixture + "/a" || fm.rows.length < 100) return
          probe.kv("remoteUriDetected", fm._isRemoteUri("sftp://host/home")
            && fm._isRemoteUri("smb://server/share")
            && !fm._isRemoteUri("/tmp") && !fm._isRemoteUri("file:///tmp"))
          probe.kv("remoteParent", fm._parentLocation("sftp://user@host/a/b")
            === "sftp://user@host/a"
            && fm._parentLocation("sftp://host/a") === "sftp://host"
            && fm._parentLocation("sftp://host") === "")
          probe.kv("remoteName", fm._locationName("sftp://host/a%20b") === "a b")
          const remoteCrumbs = fm._buildCrumbs("sftp://host/a/b")
          probe.kv("remoteCrumbs", remoteCrumbs.length === 3
            && remoteCrumbs[0].path === "sftp://host"
            && remoteCrumbs[1].path === "sftp://host/a"
            && remoteCrumbs[2].path === "sftp://host/a/b")
          FileManagerApp.setPref("view", "list")
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          const compact = probe.findNamed(content, "fileManagerCompactList")
          const details = probe.findNamed(content, "fileManagerList")
          const header = probe.findNamed(content, "fileManagerDetailsHeader")
          const hbar = probe.findNamed(content, "fileManagerHorizontalScroll")
          // Let the view crossfade finish; until then the outgoing details
          // view stays visible under the incoming list.
          if (!compact || !compact.visible || compact.count < 100
              || compact.opacity < 1 || hbar === null || !hbar.visible) return
          probe.kv("compactVisible", compact.visible)
          probe.kv("detailsHidden", details !== null && !details.visible)
          probe.kv("headerHidden", header !== null && !header.visible)
          probe.kv("flowVertical", compact.flow === GridView.FlowTopToBottom)
          const row0 = compact.itemAtIndex(0)
          const rows = Math.max(1, Math.floor(compact.height / fm.rowHeight))
          const colOne = compact.itemAtIndex(rows)
          probe.kv("rowHeightMatches", row0 !== null && row0.height === fm.rowHeight)
          probe.kv("columnWidthMatches", row0 !== null
            && Math.abs(row0.width - fm.listColumnWidth) < 0.5)
          probe.kv("columnFlow", colOne !== null && row0 !== null
            && colOne.x > row0.x + 1 && Math.abs(colOne.y - row0.y) < 0.5)
          const third = compact.itemAtIndex(3)
          if (third !== null) {
            const listing = probe.findNamed(content, "fileManagerListing")
            const at = third.mapToItem(listing, third.width / 2, third.height / 2)
            probe.kv("clickMapsRow", fm._rowIndexAt(at.x, at.y) === 3)
          } else {
            probe.kv("clickMapsRow", false)
          }
          probe.kv("horizontalOverflow", compact.contentWidth > compact.width + 0.5)
          fm._selectIndex(0, 0, true)
          fm._step(1, 0)
          probe.kv("downStepsOneRow", fm.selectedPath === fm.rows[1].path)
          fm._selectIndex(0, 0, true)
          fm._horizontalStep(1, 0)
          probe.kv("rightStepsOneColumn", fm.selectedPath === fm.rows[rows].path)
          const escape = { key: Qt.Key_Escape, modifiers: 0, accepted: false }
          fm._keyPressed(escape)
          probe.kv("escapeClearsSelection", escape.accepted && fm.selectedCount === 0)
          FileManagerApp.setPref("view", "details")
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          const compact = probe.findNamed(content, "fileManagerCompactList")
          const details = probe.findNamed(content, "fileManagerList")
          const header = probe.findNamed(content, "fileManagerDetailsHeader")
          if (!details || details.opacity < 1) return
          probe.kv("detailsRestored", details !== null && details.visible
            && header !== null && header.visible
            && compact !== null && !compact.visible)
          // Clicking an empty surface gives the path editor up without
          // requiring Escape or a second click on the field.
          fm._openPathEditor("main")
          fm._focusView()
          probe.kv("emptySpaceDismissesPathEditor", !fm.pathEditing)
          // Percent-escaped file URI with a query becomes the folder path.
          fm._openPathEditor("main")
          fm.pathDraft = "file://" + probe.fixture + "/a/with%20space?ignored=1"
          fm._acceptPath()
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          if (fm.loading || fm.rows.length < 2) return
          probe.kv("uriReached", fm.dir === probe.fixture + "/a/with space")
          probe.kv("uriRows", fm.rows.length)
          // Alt+Enter with nothing selected describes the current folder.
          fm._clearSelection()
          fm._propertiesForFocused()
          probe.phase = 30
          return
        }
        if (probe.phase === 30) {
          if (!fm.promptOpen) return
          probe.kv("folderProperties", fm.prompt.kind === "properties")
          probe.kv("folderPropertiesName", fm.prompt.message === "with space")
          fm._closePrompt()
          probe.phase = 31
          return
        }
        if (probe.phase === 31) {
          if (fm.promptOpen) return
          const at = fm.rows.findIndex(row => row.name === "broken link")
          fm._selectIndex(at, 0, true)
          fm._propertiesForFocused()
          probe.phase = 32
          return
        }
        if (probe.phase === 32) {
          if (!fm.promptOpen || fm.prompt.kind !== "properties") return
          const target = (fm.prompt.lines ?? []).find(line => line.label === "Target")
          probe.kv("brokenTargetLine", target !== undefined)
          probe.kv("brokenTargetPath", target !== undefined
            && target.value === probe.fixture + "/a/missing-target")
          probe.kv("brokenTargetFlag", target !== undefined && target.error === true)
          probe.kv("brokenTargetSuffix", target !== undefined && target.suffix === "(broken)")
          const suffix = probe.findAllNamed(content, "fileManagerPromptLineSuffix")
            .filter(text => text.text === "(broken)")
          probe.kv("brokenSuffixRendered", suffix.length === 1 && suffix[0].visible)
          probe.kv("brokenSuffixItalic", suffix.length === 1 && suffix[0].font.italic)
          const value = probe.findAllNamed(content, "fileManagerPromptLineValue")
            .find(text => String(text.text).indexOf("missing-target") >= 0)
          probe.kv("brokenPathRed", value !== undefined
            && String(value.color).toLowerCase() === String(Ui.solid("red")).toLowerCase())
          fm._closePrompt()
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          if (fm.promptOpen) return
          fm._navigate(probe.fixture + "/a", false)
          FileManagerApp.setPref("splitView", "list")
          fm._toggleSplitView()
          probe.phase = 40
          return
        }
        if (probe.phase === 40) {
          const splitCompact = probe.findNamed(content, "fileManagerSplitCompactList")
          const splitList = probe.findNamed(content, "fileManagerSplitList")
          const splitHeader = probe.findNamed(content, "fileManagerSplitDetailsHeader")
          if (splitCompact === null || !splitCompact.visible
              || splitCompact.opacity < 1 || fm.splitRows.length < 100)
            return
          probe.kv("splitCompactVisible", splitCompact.visible)
          probe.kv("splitDetailsHidden", splitList !== null && !splitList.visible)
          probe.kv("splitHeaderHidden", splitHeader !== null && !splitHeader.visible)
          const target = splitCompact.itemAtIndex(2)
          if (target !== null) {
            const viewLocal = target.mapToItem(splitCompact,
              target.width / 2, target.height / 2)
            const areaX = viewLocal.x + splitCompact.x
            const areaY = viewLocal.y + splitCompact.y
            probe.kv("splitClickMapsRow", fm._splitRowIndexAt(areaX, areaY) === 2)
          } else {
            probe.kv("splitClickMapsRow", false)
          }
          probe.splitTabA = fm.activeSplitTabId
          probe.kv("splitTabBefore", fm.splitRows.length)
          fm._newSplitTab(probe.fixture + "/b", true)
          probe.phase = 5
          return
        }
        if (probe.phase === 5) {
          if (fm.splitLoading || fm.splitDir !== probe.fixture + "/b"
              || fm.splitRows.length < 1) return
          fm._activateSplitTab(probe.splitTabA)
          probe.kv("splitRestoreRows", fm.splitRows.length)
          probe.kv("splitRestoreLoading", fm.splitLoading)
          probe.kv("splitRestoreDir", fm.splitDir === probe.fixture + "/a")
          probe.phase = 6
          return
        }
        if (probe.phase === 6) {
          if (fm.splitRows.length < 100) return
          probe.kv("splitRevalidated", true)
          probe.kv("probe.error", "")
          console.log("##DONE##")
          stateTimer.stop()
        }
      } catch (e) {
        probe.kv("probe.error", "phase " + probe.phase + ": " + (e && e.message ? e.message : e))
        console.log("##DONE##")
        stateTimer.stop()
      }
    }
  }
}
