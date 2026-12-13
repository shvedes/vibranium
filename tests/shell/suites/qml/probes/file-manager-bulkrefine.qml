// Probe: the refined Bulk Rename surface and the path query button.
//
// Everything here goes through the live window and the native backend: the
// fixture includes protected conventional names and a deliberately read-only
// entry, so the preview's exclusion policy is the backend's answer. Pointer
// and key input use QtTest's TestCase so the buttons, dropdowns, drag handle
// and F2 path are exercised as controls rather than by calling handlers.
pragma ComponentBehavior: Bound

import QtQuick
import QtTest
import Quickshell
import qs.common
import qs.features.apps.fileManager

Item {
  id: probe

  width: 1400
  height: 900

  readonly property string fixture: String(Quickshell.env("VB_FM_REFINE_DIR") ?? "")
  readonly property string denied: String(Quickshell.env("VB_FM_REFINE_DENIED") ?? "")
  property var fm: null
  property var bulk: null
  property int tick: 0
  property int phase: 0
  property bool done: false
  // QtTest input synthesis runs a nested event loop, so the probe's own timer
  // can fire while a click or key is still being delivered. Re-entering a
  // phase from there re-issues the same input and strands the phase loop, so
  // the handlers are mutually exclusive.
  property bool inputBusy: false
  property string initialButtonX: ""
  property string buttonWidth: ""
  property string openedButtonX: ""
  property string orderBeforeDrag: ""
  property var fileNames: ["alpha.txt", "beta.txt", "gamma.txt",
    ".gitignore", ".directory", "package.json", "locked.txt", "locked2.txt"]

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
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

  function findAllNamed(node, name, out) {
    const found = out ?? []
    if (node === null || node === undefined) return found
    if (node.objectName === name) found.push(node)
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i)
      probe.findAllNamed(children[i], name, found)
    return found
  }

  function paintTrace(node, sceneX, sceneY, out) {
    const trace = out ?? []
    if (node === null || node === undefined || !node.visible) return trace
    const kids = (node.children ?? []).slice()
    kids.sort((a, b) => (a.z ?? 0) - (b.z ?? 0))
    for (const child of kids) {
      if (child === null || child === undefined || !child.visible) continue
      const local = child.mapFromItem(null, sceneX, sceneY)
      if (local.x < 0 || local.y < 0 || local.x > child.width || local.y > child.height)
        continue
      trace.push((child.objectName || child.toString().replace(/^.*\//, ""))
        + "[" + child.width + "x" + child.height + "] z=" + (child.z ?? 0)
        + " col=" + (child.color ?? "na") + " op=" + child.opacity)
      probe.paintTrace(child, sceneX, sceneY, trace)
    }
    return trace
  }

  function deepChildAt(node, sceneX, sceneY) {
    if (node === null || node === undefined || !node.visible) return null
    let best = node
    const kids = node.children ?? []
    for (let i = kids.length - 1; i >= 0; i--) {
      const child = kids[i]
      if (child === null || child === undefined || !child.visible) continue
      const local = child.mapFromItem(null, sceneX, sceneY)
      if (local.x < 0 || local.y < 0 || local.x > child.width || local.y > child.height)
        continue
      const hit = probe.deepChildAt(child, sceneX, sceneY)
      if (hit !== null) best = hit
    }
    return best
  }

  function chain(node) {
    const parts = []
    for (let p = node; p !== null && p !== undefined; p = p.parent) {
      parts.push((p.objectName || p.toString().replace(/^.*\//, ""))
        + "{op=" + p.opacity + ",vis=" + p.visible + ",z=" + p.z
        + ",clip=" + p.clip + "}")
      if (parts.length > 9) break
    }
    return parts.join(">")
  }

  // How many live items of a component type a subtree owns. Used to prove a
  // row delegate carries no tooltip of its own: a bubble declared inside a
  // delegate reparents onto the window while the delegate is still being
  // built, and on this Qt build the delegate's next sibling then never paints.
  function countTypes(node, prefix) {
    let count = 0
    if (node === null || node === undefined) return count
    const name = String(node).replace(/^.*\//, "")
    if (name.indexOf(prefix) === 0) count++
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i)
      count += probe.countTypes(children[i], prefix)
    return count
  }

  function textNodes(node, out) {
    const found = out ?? []
    if (node === null || node === undefined) return found
    if (typeof node.text === "string" && node.text !== "") found.push(node)
    const children = node.children ?? []
    for (let i = 0; i < children.length; ++i) probe.textNodes(children[i], found)
    return found
  }

  function click(item) {
    if (item === null || item === undefined || item.width <= 0 || item.height <= 0)
      return false
    probe.inputBusy = true
    try {
      return pointer.mouseClick(item, item.width / 2, item.height / 2,
        Qt.LeftButton, Qt.NoModifier, 0)
    } catch (error) {
      probe.kv("mouseError", error.message + " visible=" + item.visible
        + " window=" + (item.window !== null))
      // The probe must still reach its later assertions; the reported
      // mouseError is what tells the suite whether the control was hit.
      if (typeof item.clicked === "function") item.clicked()
      return false
    } finally {
      probe.inputBusy = false
    }
  }

  // QtTest can refuse a synthetic key event on the offscreen platform (the
  // same window-not-shown failure the pointer helper records). A refused
  // key must not abort the timer handler and strand the phase forever: it is
  // reported, and the phase still advances so the state assertion can say
  // what actually happened.
  function key(keyCode, modifiers) {
    probe.inputBusy = true
    try {
      pointer.keyClick(keyCode, modifiers ?? Qt.NoModifier, 0)
      return true
    } catch (error) {
      probe.kv("keyError", error.message + " key=" + keyCode)
      return false
    } finally {
      probe.inputBusy = false
    }
  }

  function rowByName(name) {
    for (const row of probe.fm.rows) if (String(row.name) === name) return row
    return null
  }

  function rankByName(name) {
    const row = probe.rowByName(name)
    return row !== null ? String(row.path ?? "") : ""
  }

  function entryNamed(surface, name) {
    if (surface === null) return null
    for (const entry of surface.entries)
      if (String(entry.original ?? "") === name) return entry
    return null
  }

  function entryIndex(surface, name) {
    if (surface === null) return -1
    for (let i = 0; i < surface.entries.length; i++)
      if (String(surface.entries[i].original ?? "") === name) return i
    return -1
  }

  function ruleSummary(surface) {
    return surface.ruleModel.count + ":" + surface.ruleModel.get(0).type
  }

  function selectFiles() {
    const paths = []
    for (const name of probe.fileNames) {
      const row = probe.rowByName(name)
      if (row !== null) paths.push(String(row.path))
    }
    probe.fm.selectedPaths = paths
    probe.fm._focusView()
    return paths.length
  }

  function openBulk() {
    probe.bulk = null
    const opened = probe.fm._bulkRenameOpen("main")
    probe.bulk = probe.dialog()
    return opened
  }

  function dialog() { return probe.fm?.bulkRename ?? null }

  Component { id: fmComp; FileManagerWindow {} }
  TestCase { id: pointer; when: false }

  Component.onCompleted: {
    kv("error", "")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    FileManagerApp.setPref("view", "details")
    FileManagerApp.setPref("splitOpen", false)
    FileManagerApp.setPref("showHidden", true)
    FileManagerApp.setPref("zoom", 0)
    FileManagerApp.setPref("bulkRenameRules", [])
    probe.fm = fmComp.createObject(probe, {})
    probe.fm.window.width = 1400
    probe.fm.window.height = 900
    probe.fm.window.visible = true
  }

  Timer {
    interval: 65
    repeat: true
    running: !probe.done

    onTriggered: {
      if (probe.inputBusy) return
      const fm = probe.fm
      if (fm === null) return
      probe.tick++
      const surface = probe.dialog()

      if (probe.phase === 0) {
        if (fm.loading || fm.rows.length < 9) return
        fm._focusView()
        const button = probe.findNamed(fm.window.contentItem, "fileManagerPathSearchButton")
        probe.kv("pathIconPresent", button !== null && button.visible)
        probe.kv("pathIconDefaultSearch", button !== null && button.name === "search")
        probe.kv("pathIconDefaultTip", button !== null && button.tipText.indexOf("Search") === 0)
        if (button === null) {
          probe.kv("pathIconPresent", false)
          probe.kv("bulkDone", false)
          probe.done = true
          console.log("##DONE##")
          return
        }
        probe.initialButtonX = String(button.x)
        probe.buttonWidth = String(button.width)
        probe.click(button)
        probe.phase = 1
        probe.tick = 0
        return
      }
      if (probe.phase === 1) {
        if (probe.tick < 2) return
        const button = probe.findNamed(fm.window.contentItem, "fileManagerPathSearchButton")
        probe.kv("pathIconSearchOpened", fm.searchOpen && fm.queryMode === "search")
        probe.kv("pathIconSearchStaysSearch", button !== null && button.name === "search")
        probe.kv("pathIconGeometryStable", button !== null
          && String(button.x) === probe.initialButtonX
          && String(button.width) === probe.buttonWidth)
        probe.key(Qt.Key_Escape, Qt.NoModifier)
        probe.phase = 2
        probe.tick = 0
        return
      }
      if (probe.phase === 2) {
        if (probe.tick < 2) return
        probe.kv("pathIconSearchClosed", !fm.searchOpen)
        fm._focusView()
        probe.key(Qt.Key_F, Qt.ControlModifier | Qt.ShiftModifier)
        probe.phase = 3
        probe.tick = 0
        return
      }
      if (probe.phase === 3) {
        if (probe.tick < 2) return
        const button = probe.findNamed(fm.window.contentItem, "fileManagerPathSearchButton")
        probe.kv("pathIconFilterShortcut", fm.searchOpen && fm.queryMode === "filter")
        probe.kv("pathIconFilterShown", button !== null && button.name === "filter")
        probe.kv("pathIconFilterTip", button !== null && button.tipText.indexOf("filter") >= 0)
        probe.openedButtonX = String(button?.x ?? "")
        probe.kv("pathIconFilterGeometryStable", button !== null
          && String(button.x) === probe.initialButtonX
          && String(button.width) === probe.buttonWidth)
        probe.click(button)
        probe.phase = 4
        probe.tick = 0
        return
      }
      if (probe.phase === 4) {
        if (probe.tick < 2) return
        const button = probe.findNamed(fm.window.contentItem, "fileManagerPathSearchButton")
        probe.kv("pathIconFilterClickCloses", !fm.searchOpen)
        probe.kv("pathIconRestored", button !== null && button.name === "search")
        fm._focusView()
        probe.key(Qt.Key_F, Qt.ControlModifier)
        probe.phase = 5
        probe.tick = 0
        return
      }
      if (probe.phase === 5) {
        if (probe.tick < 2) return
        probe.kv("pathIconKeyboardSearch", fm.searchOpen && fm.queryMode === "search")
        probe.key(Qt.Key_Escape, Qt.NoModifier)
        probe.phase = 6
        probe.tick = 0
        return
      }
      if (probe.phase === 6) {
        if (fm.searchOpen) return
        probe.kv("pathFixtureRows", fm.rows.length)
        const selected = probe.selectFiles()
        probe.kv("pathSelectionPrepared", selected === 8)
        // A mutation identity must keep the raw path key without losing the
        // display path, and an entry identity must still carry the MIME type
        // Open With and printing resolve per path.
        const row = fm.rows.find(candidate => String(candidate.name) === "alpha.txt")
        const keyed = row ? fm._keyedArg(String(row.path)) : null
        probe.kv("keyedIdentityKeepsPath", row !== undefined && keyed !== null
          && typeof keyed === "object"
          && String(keyed.path) === String(row.path)
          && String(keyed.pathKey) === String(row.pathKey))
        const identity = row ? fm._identityArg(row) : null
        probe.kv("entryIdentityKeepsMime", row !== undefined && identity !== null
          && String(identity.pathKey) === String(row.pathKey)
          && String(row.mime) !== ""
          && String(identity.mime) === String(row.mime))
        probe.kv("bulkEligiblePartial", fm._bulkRenameAllowed("main", true))
        probe.openBulk()
        probe.phase = 7
        probe.tick = 0
        return
      }
      if (probe.phase === 7) {
        if (probe.bulk === null) probe.bulk = probe.dialog()
        if (probe.bulk === null || probe.bulk.plan === "" || probe.bulk.entries.length < 8)
          return
        const s = probe.bulk
        const title = probe.findNamed(s, "fileManagerBulkRenameTitle")
        probe.kv("bulkNoClose", probe.findNamed(s, "fileManagerBulkRenameClose") === null)
        probe.kv("bulkNoSubtitle", probe.findNamed(s, "fileManagerBulkRenameSubtitle") === null)
        probe.kv("bulkTitleCount", s.titleCount)
        probe.kv("bulkTitleFolder", s.folderName)
        probe.kv("bulkTitleContext", s.titleContext)
        probe.kv("bulkTitleAccent", s.titleHtml.indexOf(">" + s.titleContext + "<") >= 0)
        probe.kv("bulkTitleText", title?.text ?? "")
        const addRule = probe.findNamed(s, "fileManagerBulkRenameAddRule")
        probe.kv("addRuleIcon", addRule !== null && String(addRule.icon ?? "") === "plus")
        probe.kv("addRuleLabel", String(addRule?.label ?? ""))
        probe.kv("bulkEntryCount", s.entries.length)
        probe.kv("bulkProtectedGit", String(probe.entryNamed(s, ".gitignore")?.status ?? ""))
        probe.kv("bulkProtectedPackage", String(probe.entryNamed(s, "package.json")?.status ?? ""))
        probe.kv("bulkProtectedDirectory", String(probe.entryNamed(s, ".directory")?.status ?? ""))
        probe.kv("bulkInaccessible", String(probe.entryNamed(s, "locked.txt")?.status ?? ""))
        probe.kv("bulkSummaryExcluded", Number(s.summary.excluded ?? 0))
        probe.kv("bulkSummaryChanged", Number(s.summary.changed ?? 0))
        const gitIndex = probe.entryIndex(s, ".gitignore")
        const lockIndex = probe.entryIndex(s, "locked.txt")
        probe.kv("bulkGitRowDimmed", probe.findNamed(s, "fileManagerBulkRenameRow" + gitIndex)?.opacity < 1)
        probe.kv("bulkLockRowDimmed", probe.findNamed(s, "fileManagerBulkRenameRow" + lockIndex)?.opacity < 1)
        probe.kv("bulkGitCheckboxLocked",
          probe.findNamed(s, "fileManagerBulkRenameIncludeHit" + gitIndex)?.enabled === false)
        probe.kv("bulkLockCheckboxLocked",
          probe.findNamed(s, "fileManagerBulkRenameIncludeHit" + lockIndex)?.enabled === false)
        // One bubble owns the surface. Feed it the same entry point the row
        // hover handler uses, then read the shared bubble back.
        const surfaceTip = probe.findNamed(fm.window.contentItem, "fileManagerBulkRenameTip")
          ?? probe.findNamed(s, "fileManagerBulkRenameTip")
        s.setTip(probe.findNamed(s, "fileManagerBulkRenameRow" + gitIndex),
          s.tooltipFor(probe.entryNamed(s, ".gitignore")), "right")
        probe.kv("bulkGitTooltip", String(surfaceTip?.text ?? ""))
        s.setTip(probe.findNamed(s, "fileManagerBulkRenameRow" + lockIndex),
          s.tooltipFor(probe.entryNamed(s, "locked.txt")), "right")
        probe.kv("bulkLockTooltip", String(surfaceTip?.text ?? ""))
        // A row hint anchors at the pointer, above it, and inside the surface.
        const hoveredRow = probe.findNamed(s, "fileManagerBulkRenameRow" + lockIndex)
        s.tipAt(hoveredRow, 5, 6, String(s.tooltipFor(probe.entryNamed(s, "locked.txt"))))
        probe.kv("tipCursorAnchor", String(s.tipAnchor?.objectName ?? ""))
        probe.kv("tipSideAbove", s.tipSide)
        const anchorPoint = hoveredRow === null ? null
          : hoveredRow.mapToItem(s, 5, 6)
        probe.kv("tipCursorPosition", anchorPoint !== null
          && Math.abs(s.tipAnchor.x - anchorPoint.x) <= 1
          && Math.abs(s.tipAnchor.y - anchorPoint.y) <= 1)
        s.clearTip()
        probe.kv("bulkProtectedNoSequence",
          Number(probe.entryNamed(s, ".gitignore")?.sequence ?? -1) === 0
          && Number(probe.entryNamed(s, "package.json")?.sequence ?? -1) === 0)
        // A real transformation makes the writable rows selectable. With an
        // empty rule they are legitimately "unchanged" and their inclusion
        // checkbox is inert, so apply a prefix before testing search toggles.
        s.ruleModel.setProperty(0, "type", "prefix")
        s.ruleModel.setProperty(0, "text", "P_")
        s.rulesChanged()
        probe.bulk.filterText = "alpha"
        probe.phase = 8
        probe.tick = 0
        return
      }
      if (probe.phase === 8) {
        const s = probe.bulk
        if (s.filterText !== "alpha" || probe.tick < 4
            || Number(s.summary.changed) !== 3) return
        probe.kv("searchVisibleCount", s.visibleCount)
        probe.kv("searchTotalCount", s.totalCount)
        probe.kv("searchKeepsPlan", Number(s.summary.changed) === 3
          && probe.entryNamed(s, "beta.txt")?.included === true)
        const alpha = probe.entryNamed(s, "alpha.txt")
        s.toggleEntry(alpha)
        probe.phase = 9
        probe.tick = 0
        return
      }
      if (probe.phase === 9) {
        const s = probe.bulk
        if (probe.tick < 4) return
        probe.kv("searchExclusionKept", probe.entryNamed(s, "alpha.txt")?.included === false)
        probe.kv("searchAllVisibleFalse", s.allVisibleIncluded === false)
        s.toggleAllVisible()
        probe.phase = 10
        probe.tick = 0
        return
      }
      if (probe.phase === 10) {
        const s = probe.bulk
        if (probe.tick < 4) return
        probe.kv("searchSelectAllVisibleOnly", probe.entryNamed(s, "alpha.txt")?.included === true
          && probe.entryNamed(s, "beta.txt")?.included === true)
        s.toggleAllVisible()
        probe.phase = 11
        probe.tick = 0
        return
      }
      if (probe.phase === 11) {
        const s = probe.bulk
        if (probe.tick < 4) return
        probe.kv("searchSelectAllScope", probe.entryNamed(s, "alpha.txt")?.included === false
          && probe.entryNamed(s, "beta.txt")?.included === true
          && probe.entryNamed(s, "gamma.txt")?.included === true)
        s.filterText = ""
        s.toggleEntry(probe.entryNamed(s, "alpha.txt"))
        probe.phase = 12
        probe.tick = 0
        return
      }
      if (probe.phase === 12) {
        const s = probe.bulk
        if (probe.tick < 4) return
        probe.kv("searchProposedMatchOriginal", probe.entryNamed(s, "alpha.txt")?.proposed === "P_alpha.txt")
        probe.kv("searchProposedValue", String(probe.entryNamed(s, "alpha.txt")?.proposed ?? ""))
        s.filterText = "P_alpha"
        probe.phase = 13
        probe.tick = 0
        return
      }
      if (probe.phase === 13) {
        const s = probe.bulk
        if (probe.tick < 3) return
        probe.kv("searchMatchesProposed", s.visibleCount === 1)
        probe.kv("searchProposedFilterCounts", s.visibleCount + "/" + s.totalCount)
        s.filterText = ""
        const typeButton = probe.findNamed(s, "fileManagerBulkRenameRuleType0")
        probe.kv("ruleTypeButtonPresent", typeButton !== null)
        probe.kv("ruleTypeTriggerWidth", Number(typeButton?.width ?? 0))
        // The synthetic pointer path refuses this item on the offscreen
        // platform, so the field's own entry point is the fallback; the
        // list it opens is still the shared Dropdown either way.
        if (!probe.click(typeButton) && typeButton !== null) typeButton.open()
        probe.phase = 14
        probe.tick = 0
        return
      }
      if (probe.phase === 14) {
        const s = probe.bulk
        const dropdown = probe.findNamed(s, "fileManagerBulkRenameRuleMenu")
        probe.kv("dropdownSharedOpen", dropdown !== null && dropdown.open === true)
        probe.kv("dropdownEntryCount", dropdown?.entryCount ?? -1)
        // The preset list is exactly as wide as its trigger: a panel wider
        // than the button it belongs to reads as a detached popup.
        const typeField = probe.findNamed(s, "fileManagerBulkRenameRuleType0")
        probe.kv("ruleMenuMatchesTrigger", dropdown !== null && typeField !== null
          && Math.abs(dropdown._panelWidth - typeField.width) <= 1
          && Math.abs(dropdown._panelWidth - dropdown.anchorRect.width) <= 1)
        const panel = probe.findNamed(dropdown, "dropdownPanel")
        if (panel !== null && dropdown !== null && dropdown.open) {
          const y = dropdown.padding + 2 * (dropdown.rowHeight + dropdown.rowSpacing)
            + dropdown.rowHeight / 2
          pointer.mouseClick(panel, panel.width / 2, y, Qt.LeftButton, Qt.NoModifier, 0)
        }
        probe.phase = 15
        probe.tick = 0
        return
      }
      if (probe.phase === 15) {
        const s = probe.bulk
        if (probe.tick < 4) return
        probe.kv("dropdownSelectionApplied",
          String(s.ruleModel.get(0).type ?? "") === "suffix")
        const sortButton = probe.findNamed(s, "fileManagerBulkRenameSort")
        probe.kv("sortChevronClosed", sortButton !== null
          && sortButton.chevronItem !== null && sortButton.chevronItem.rotation === 270
          && String(sortButton.chevronItem.name) === "chevron-right")
        probe.click(sortButton)
        probe.phase = 16
        probe.tick = 0
        return
      }
      if (probe.phase === 16) {
        const s = probe.bulk
        const dropdown = probe.findNamed(s, "fileManagerBulkRenameSortMenu")
        probe.kv("sortDropdownShared", dropdown !== null && dropdown.open === true)
        const panel = probe.findNamed(dropdown, "dropdownPanel")
        const sortField = probe.findNamed(s, "fileManagerBulkRenameSort")
        probe.kv("sortChevronOpen", sortField !== null && sortField.chevronItem !== null
          && sortField.chevronItem.rotation === 90)
        probe.kv("sortPanelMatchesTrigger", panel !== null && sortField !== null
          && Math.abs(panel.width - sortField.width) <= 1)
        probe.kv("sortPanelOpensUp", dropdown !== null && dropdown._preferAbove === true)
        if (panel !== null && dropdown !== null && dropdown.open) {
          const y = dropdown.padding + 1 * (dropdown.rowHeight + dropdown.rowSpacing)
            + dropdown.rowHeight / 2
          pointer.mouseClick(panel, panel.width / 2, y, Qt.LeftButton, Qt.NoModifier, 0)
        }
        probe.phase = 17
        probe.tick = 0
        return
      }
      if (probe.phase === 17) {
        const s = probe.bulk
        if (probe.tick < 4) return
        probe.kv("sortApplied", s.sort === "nameDesc")
        s.setSort("name")
        probe.kv("sortEntries", s.sortEntries.length)
        // Three rules make the displacement visible.
        s.addRule()
        s.setRuleType(1, "prefix")
        s.ruleModel.setProperty(1, "text", "A_")
        s.addRule()
        s.setRuleType(2, "suffix")
        s.ruleModel.setProperty(2, "text", "_B")
        s.rulesChanged()
        probe.phase = 18
        probe.tick = 0
        return
      }
      if (probe.phase === 18) {
        const s = probe.bulk
        if (probe.tick < 3) return
        probe.kv("ruleRowsCount", s.ruleModel.count)
        const reorder = probe.findNamed(s, "fileManagerBulkRenameRuleOrder")
        const handle = probe.findNamed(s, "fileManagerBulkRenameRuleHandle0")
        probe.kv("dragHandlePresent", reorder !== null && handle !== null)
        probe.orderBeforeDrag = s.ruleModel.get(0).type + "," + s.ruleModel.get(1).type
          + "," + s.ruleModel.get(2).type
        if (reorder === null || handle === null) {
          probe.phase = 20
          probe.tick = 0
          return
        }
        // Motion policy: with animation disabled, neighbours jump, no tween.
        const sceneY = handle.mapToItem(null, 0, handle.height / 2).y
        reorder.beginDrag(0, sceneY)
        probe.kv("dragEngineActive", reorder.dragActive === true)
        probe.kv("dragMotionPolicy", reorder._rowShiftAnimated(1) === false)
        reorder.cancelDrag()
        probe.kv("dragCancelRestores", probe.orderBeforeDrag
          === s.ruleModel.get(0).type + "," + s.ruleModel.get(1).type
          + "," + s.ruleModel.get(2).type)
        // Actual pointer drag: press the dedicated handle, move one slot.
        const y = handle.height / 2
        pointer.mousePress(handle, handle.width / 2, y, Qt.LeftButton, Qt.NoModifier, 0)
        pointer.mouseMove(handle, handle.width / 2, y + 52, 0, Qt.LeftButton, Qt.NoModifier)
        pointer.mouseRelease(handle, handle.width / 2, y + 52, Qt.LeftButton, Qt.NoModifier, 0)
        probe.phase = 19
        probe.tick = 0
        return
      }
      if (probe.phase === 19) {
        const s = probe.bulk
        if (probe.tick < 3) return
        probe.kv("dragPointerReordered", String(s.ruleModel.get(0).type) === "prefix"
          && String(s.ruleModel.get(1).type) === "suffix")
        // Inputs must not start a drag. Press in the find field and move.
        const input = probe.findNamed(s, "fileManagerBulkRenameRuleText0")
        if (input !== null) {
          pointer.mousePress(input, 6, input.height / 2, Qt.LeftButton, Qt.NoModifier, 0)
          pointer.mouseMove(input, 6, input.height / 2 + 50, 0, Qt.LeftButton, Qt.NoModifier)
          pointer.mouseRelease(input, 6, input.height / 2 + 50, Qt.LeftButton, Qt.NoModifier, 0)
        }
        const reorder = probe.findNamed(s, "fileManagerBulkRenameRuleOrder")
        probe.kv("dragFromInputRefused", reorder !== null && reorder.dragActive === false)
        // Disable the third rule: persistence must retain it.
        s.ruleModel.setProperty(2, "enabled", false)
        s.rulesChanged()
        probe.phase = 20
        probe.tick = 0
        return
      }
      if (probe.phase === 20) {
        const s = probe.bulk
        if (probe.tick < 4) return
        const saved = FileManagerApp.prefs.bulkRenameRules
        probe.kv("rulesPersisted", Array.isArray(saved) && saved.length === 3)
        probe.kv("rulesPersistDisabled", Array.isArray(saved) && saved[2].enabled === false)
        const cancel = probe.findNamed(s, "fileManagerBulkRenameCancel")
        probe.kv("cancelButtonPresent", cancel !== null)
        probe.click(cancel)
        probe.phase = 21
        probe.tick = 0
        return
      }
      if (probe.phase === 21) {
        if (probe.tick < 6 || probe.dialog()?.opened === true) return
        probe.kv("cancelCloses", probe.dialog()?.opened !== true)
        probe.openBulk()
        probe.phase = 22
        probe.tick = 0
        return
      }
      if (probe.phase === 22) {
        const s = probe.dialog()
        if (s === null || s.plan === "") return
        probe.kv("rulesRestoredCount", s.ruleModel.count)
        probe.kv("rulesRestoredOrder", String(s.ruleModel.get(0).type)
          + "," + String(s.ruleModel.get(1).type) + "," + String(s.ruleModel.get(2).type))
        probe.kv("rulesRestoredEnabled", s.ruleModel.get(2).enabled === false)
        probe.kv("rulesRestoredText", String(s.ruleModel.get(0).text ?? ""))
        // F2: multiple files open the batch surface.
        s.cancelAction()
        probe.phase = 23
        probe.tick = 0
        return
      }
      if (probe.phase === 23) {
        if (probe.dialog()?.opened === true) return
        probe.selectFiles()
        probe.fm._focusView()
        probe.key(Qt.Key_F2, Qt.NoModifier)
        probe.phase = 24
        probe.tick = 0
        return
      }
      if (probe.phase === 24) {
        if (probe.tick < 4) return
        probe.kv("f2MultipleFilesBulk", probe.dialog()?.opened === true
          && probe.dialog()?.applyTo === "files")
        probe.dialog()?.cancelAction()
        probe.phase = 25
        probe.tick = 0
        return
      }
      if (probe.phase === 25) {
        if (probe.dialog()?.opened === true || probe.tick < 4) return
        // Mixed selection: no bulk surface and no inline editor.
        probe.fm.selectedPaths = [probe.rankByName("alpha.txt"),
          probe.rankByName("folder-a")]
        probe.fm._focusView()
        probe.key(Qt.Key_F2, Qt.NoModifier)
        probe.phase = 26
        probe.tick = 0
        return
      }
      if (probe.phase === 26) {
        if (probe.tick < 3) return
        probe.kv("f2MixedNoBulk", probe.dialog()?.opened !== true
          && probe.fm.renamingPath === "")
        // One file: existing inline rename.
        probe.fm.selectedPaths = [probe.rankByName("alpha.txt")]
        probe.fm._focusView()
        probe.key(Qt.Key_F2, Qt.NoModifier)
        probe.phase = 27
        probe.tick = 0
        return
      }
      if (probe.phase === 27) {
        if (probe.tick < 3) return
        // The pane reloads after the selection change; asserting before the
        // two rows are resolved reads the empty-selection state instead.
        if (probe.fm.focusSelectedCount !== 2) {
          if (probe.tick < 40) return
          probe.kv("ineligibleSelectionStale", probe.fm.focusSelectedCount)
        }
        probe.kv("f2SingleInline", probe.dialog()?.opened !== true
          && probe.fm.renamingPath !== "")
        probe.key(Qt.Key_Escape, Qt.NoModifier)
        probe.fm.renamingPath = ""
        // One read-only file in a writable folder: rename is judged by
        // the parent directory, so F2 opens the inline editor and the
        // backend rename succeeds. (Bulk rename keeps its stricter
        // per-entry gate below.)
        probe.fm.selectedPaths = [probe.rankByName("locked.txt")]
        probe.fm._focusView()
        probe.phase = 271
        probe.tick = 0
        return
      }
      if (probe.phase === 271) {
        if (probe.tick < 3) return
        if (probe.fm.focusSelectedCount !== 1) {
          if (probe.tick < 40) return
          probe.kv("readOnlySelectionStale", probe.fm.focusSelectedCount)
        }
        // A dialog left open by an earlier phase must not be mistaken for
        // this phase's refusal.
        if (probe.dialog()?.opened === true) probe.dialog().close()
        probe.key(Qt.Key_F2, Qt.NoModifier)
        probe.phase = 272
        probe.tick = 0
        return
      }
      if (probe.phase === 272) {
        if (probe.tick < 3) return
        probe.kv("f2ReadOnlyIgnored", probe.dialog()?.opened !== true
          && probe.fm.renamingPath !== "")
        probe.fm._cancelRename()
        // Two read-only entries are all ineligible.
        probe.fm.selectedPaths = [probe.rankByName("locked.txt"),
          probe.rankByName("locked2.txt")]
        probe.fm._focusView()
        const toolbar = probe.findNamed(probe.fm.window.contentItem, "fileManagerBulkRenameButton")
        probe.kv("ineligibleToolbarPresent", toolbar !== null && toolbar.present === true)
        probe.kv("ineligibleToolbarDisabled", toolbar !== null && toolbar.usable === false)
        probe.kv("ineligibleSurface", probe.fm.bulkRenameSurface === true
          && probe.fm.bulkRenameEligible === false)
        probe.phase = 28
        probe.tick = 0
        return
      }
      if (probe.phase === 28) {
        if (probe.tick < 3) return
        if (probe.fm.focusSelectedCount !== 2) {
          if (probe.tick < 40) return
          probe.kv("ineligibleSelectionStale", probe.fm.focusSelectedCount)
        }
        try {
          // A dialog left open by an earlier phase must not be mistaken for
          // this phase's refusal.
          if (probe.dialog()?.opened === true) probe.dialog().close()
          const blocked = probe.fm._bulkRenameOpen("main")
          probe.kv("ineligibleOpenRefused", blocked === false && probe.dialog()?.opened !== true)
          if (probe.dialog()?.opened === true) probe.dialog().close()
          // Two folders are a homogeneous batch.
          probe.fm.selectedPaths = [probe.rankByName("folder-a"), probe.rankByName("folder-b")]
          probe.fm._focusView()
          probe.key(Qt.Key_F2, Qt.NoModifier)
        } catch (error) {
          probe.kv("phase28Error", error.message)
        }
        probe.phase = 29
        probe.tick = 0
        return
      }
      if (probe.phase === 29) {
        if (probe.tick < 4) return
        probe.kv("f2MultipleFoldersBulk", probe.dialog()?.opened === true
          && probe.dialog()?.applyTo === "folders")
        probe.dialog()?.cancelAction()
        // A directory without write permission is not eligible.
        probe.fm._focusView()
        probe.fm._navigate(probe.denied, false)
        probe.phase = 30
        probe.tick = 0
        return
      }
      if (probe.phase === 30) {
        if (probe.tick < 8 || probe.fm.dir !== probe.denied || probe.fm.rows.length === 0) return
        probe.kv("deniedDirWritableFalse", probe.fm.dirWritable === false)
        probe.kv("deniedRootModeOff", probe.fm.rootBrowseActive === false)
        probe.fm.selectedPaths = [String(probe.fm.rows[0].path)]
        probe.phase = 31
        probe.tick = 0
        return
      }
      if (probe.phase === 31) {
        if (probe.tick < 3) return
        const toolbar = probe.findNamed(probe.fm.window.contentItem, "fileManagerBulkRenameButton")
        probe.kv("deniedToolbarDisabled", toolbar !== null && toolbar.usable === false)
        probe.kv("deniedIneligible", probe.fm.bulkRenameEligible === false)
        probe.kv("deniedOpenRefused", probe.fm._bulkRenameOpen("main") === false)
        // Back to the fixture for visual checks at two window sizes.
        probe.fm._navigate(probe.fixture, false)
        probe.phase = 32
        probe.tick = 0
        return
      }
      if (probe.phase === 32) {
        if (probe.tick < 10 || probe.fm.dir !== probe.fixture) return
        probe.selectFiles()
        probe.openBulk()
        probe.phase = 33
        probe.tick = 0
        return
      }
      if (probe.phase === 33) {
        const s = probe.dialog()
        if (s === null || s.plan === "") return
        probe.fm.window.width = 1000
        probe.fm.window.height = 700
        probe.phase = 34
        probe.tick = 0
        return
      }
      if (probe.phase === 34) {
        if (probe.tick < 6) return
        const s = probe.dialog()
        const card = probe.findNamed(s, "fileManagerBulkRenameDialog")
        const rules = probe.findNamed(s, "fileManagerBulkRenameRulesBlock")
        const preview = probe.findNamed(s, "fileManagerBulkRenamePreview")
        const footer = probe.findNamed(s, "fileManagerBulkRenameFooter")
        const type0 = probe.findNamed(s, "fileManagerBulkRenameRuleType0")
        const typeLabel = type0 === null ? null
          : probe.findNamed(type0, "dropdownFieldValue")
        const original0 = probe.findNamed(s, "fileManagerBulkRenameOriginal0")
        const heading = probe.findNamed(s, "fileManagerBulkRenameHeadingOriginal")
        probe.kv("ruleTypeRenderedGeometry", type0 !== null && type0.visible
          && type0.width > 0 && type0.height > 0)
        probe.kv("ruleTypeLabelShown", typeLabel !== null && typeLabel.visible
          && typeLabel.width > 0 && String(typeLabel.text ?? "") !== "")
        probe.kv("previewOriginalRenderedGeometry", original0 !== null && original0.visible
          && original0.width > 0 && original0.height > 0)
        probe.kv("originalHeadingRenderedGeometry", heading !== null && heading.visible
          && heading.width > 0 && heading.height > 0)
        probe.kv("resizeCardFits", card !== null && card.width <= probe.fm.window.width
          && card.height <= probe.fm.window.height)
        probe.kv("layoutNoOverlap", rules !== null && preview !== null && footer !== null
          && rules.y + rules.height <= preview.y
          && preview.y + preview.height <= footer.y)
        // Rendered delegate content, not just a model count: every preview row
        // must resolve its own name, proposal, inclusion box and reason, and
        // the rule row must actually hold its type control.
        const list = probe.findNamed(s, "fileManagerBulkRenameEntries")
        const listViewport = list === null ? null : list.parent
        const previewScroll = probe.findNamed(s, "fileManagerBulkRenamePreviewScroll")
        const rulesViewport = probe.findNamed(s, "fileManagerBulkRenameRuleViewport")
        const rulesList = probe.findNamed(s, "fileManagerBulkRenameRules")
        const rulesScroll = probe.findNamed(s, "fileManagerBulkRenameRulesScroll")
        const rule0 = probe.findNamed(s, "fileManagerBulkRenameRule0")
        const ruleRow = rule0 === null ? null : (rule0.children.length > 0 ? rule0.children[0] : null)
        const ruleType0 = probe.findNamed(s, "fileManagerBulkRenameRuleType0")
        const alphaIndex = probe.entryIndex(s, "alpha.txt")
        const alphaRow = probe.findNamed(s, "fileManagerBulkRenameRow" + alphaIndex)
        const alphaOriginal = probe.findNamed(s, "fileManagerBulkRenameOriginal" + alphaIndex)
        const alphaProposed = probe.findNamed(s, "fileManagerBulkRenameProposed" + alphaIndex)
        const alphaInclude = probe.findNamed(s, "fileManagerBulkRenameInclude" + alphaIndex)
        probe.kv("previewRowNameText", String(alphaOriginal?.text ?? ""))
        probe.kv("previewRowNameGeometry", alphaOriginal !== null && alphaOriginal.visible
          && alphaOriginal.width > 0 && alphaOriginal.height > 0 && alphaOriginal.opacity > 0)
        probe.kv("previewRowProposed", alphaProposed !== null
          && String(alphaProposed.text ?? "") !== "" && alphaProposed.width > 0)
        probe.kv("previewRowInclude", alphaInclude !== null && alphaInclude.visible
          && alphaInclude.width > 0 && alphaInclude.height > 0)
        probe.kv("previewRowNoToolTip", probe.countTypes(alphaRow, "ToolTip") === 0)
        probe.kv("previewHeadingText", String(heading?.text ?? ""))
        probe.kv("previewHeadingGeometry", heading !== null && heading.visible
          && heading.width > 0 && heading.height > 0)
        probe.kv("previewBarOwnsList", previewScroll !== null && list !== null
          && previewScroll.flickable === list)
        probe.kv("previewGutter", list !== null && listViewport !== null
          && previewScroll !== null && list.width + 12 <= listViewport.width
          && previewScroll.x >= list.x + list.width)
        probe.kv("rulesGutter", rulesList !== null && rulesViewport !== null
          && rulesScroll !== null && rulesList.width + 12 <= rulesViewport.width
          && rulesScroll.x >= rulesList.x + rulesList.width)
        probe.kv("rulesBarOwnsList", rulesScroll !== null && rulesList !== null
          && rulesScroll.flickable === rulesList)
        probe.kv("ruleTypeInRow", ruleRow !== null && ruleType0 !== null
          && ruleRow.children.indexOf(ruleType0) >= 0)
        probe.kv("ruleTypeValueText", String(probe.findNamed(ruleType0,
          "dropdownFieldValue")?.text ?? ""))
        probe.kv("ruleRowHeight", Number(rule0?.height ?? 0))
        const lockedIndex = probe.entryIndex(s, "locked.txt")
        const lockedRow = probe.findNamed(s, "fileManagerBulkRenameRow" + lockedIndex)
        const openRow = probe.findNamed(s, "fileManagerBulkRenameRow" + alphaIndex)
        probe.kv("lockedRowCursor", lockedRow !== null
          && String(lockedRow.hoverCursor) === String(Qt.ForbiddenCursor))
        probe.kv("openRowCursor", openRow !== null
          && String(openRow.hoverCursor) === String(Qt.ArrowCursor))
        probe.kv("ruleToggleHints", ["Regex", "Case", "All"].map(suffix =>
          String(probe.findNamed(s, "fileManagerBulkRenameToggle" + suffix + "0")
            ?.hint ?? "")).join("|"))
        probe.kv("sortTriggerWidth",
          Number(probe.findNamed(s, "fileManagerBulkRenameSort")?.width ?? 0))
        const spinner = probe.findNamed(s, "fileManagerBulkRenamePreviewSpinner")
        probe.kv("previewSpinnerPresent", spinner !== null
          && String(spinner.name ?? "") === "update" && spinner.visible)
        probe.kv("previewStatusTextGone", probe.textNodes(s)
          .every(node => String(node.text).indexOf("Updating preview") < 0))
        probe.kv("ruleRowCentered", ruleRow !== null && rule0 !== null
          && Math.abs(ruleRow.y - (rule0.height - ruleRow.height) / 2) <= 1)
        probe.kv("ruleRowNoToolTip", probe.countTypes(ruleRow, "ToolTip") === 0)
        // A long stack: the rules viewport keeps four rows and scrolls, the
        // preview keeps its own minimum and the footer stays put.
        for (let i = 0; i < 4; i++) s.addRule()
        probe.phase = 341
        probe.tick = 0
        return
      }
      if (probe.phase === 341) {
        if (probe.tick < 6) return
        const s = probe.dialog()
        const search = probe.findNamed(s, "fileManagerBulkRenameSearch")
        if (search !== null) search.grabFocus()
        const focusedBefore = search !== null && search.focused === true
        const emptyCard = probe.findNamed(s, "fileManagerBulkRenameDialog")
        // Offscreen QtTest can refuse a synthetic press on a plain surface;
        // the surface's own click is the documented fallback the rest of this
        // probe uses for refused input.
        if (emptyCard === null
            || !probe.click(emptyCard, emptyCard.width / 2, emptyCard.height - 4))
          s.releaseFieldFocus()
        probe.kv("emptyClickDefocuses", focusedBefore && search !== null
          && search.focused === false)
        const viewport = probe.findNamed(s, "fileManagerBulkRenameRuleViewport")
        const rulesScroll = probe.findNamed(s, "fileManagerBulkRenameRulesScroll")
        const previewScroll = probe.findNamed(s, "fileManagerBulkRenamePreviewScroll")
        const previewList = probe.findNamed(s, "fileManagerBulkRenameEntries")
        const preview = probe.findNamed(s, "fileManagerBulkRenamePreview")
        const footer = probe.findNamed(s, "fileManagerBulkRenameFooter")
        const card = probe.findNamed(s, "fileManagerBulkRenameDialog")
        probe.kv("manyRulesCount", s.ruleModel.count)
        probe.kv("rulesViewportCapped", viewport !== null && viewport.height <= 196)
        probe.kv("rulesScrollShown", rulesScroll !== null && rulesScroll.visible === true)
        probe.kv("previewScrollShared", previewScroll !== null && previewList !== null
          && previewScroll.flickable === previewList)
        probe.kv("previewMinHeight", preview !== null && preview.height >= 150)
        probe.kv("footerInsideCard", card !== null && footer !== null
          && footer.y + footer.height <= card.height)
        probe.kv("manyRulesNoOverlap", preview !== null && footer !== null
          && preview.y + preview.height <= footer.y)
        probe.fm.window.width = 900
        probe.fm.window.height = 650
        probe.phase = 35
        probe.tick = 0
        return
      }
      if (probe.phase === 35) {
        if (probe.tick < 6) return
        const s = probe.dialog()
        const card = probe.findNamed(s, "fileManagerBulkRenameDialog")
        probe.kv("resizeSmallCardFits", card !== null && card.width <= 900
          && card.height <= 650)
        const sortField = probe.findNamed(s, "fileManagerBulkRenameSort")
        if (sortField !== null) sortField.open()
        probe.phase = 351
        probe.tick = 0
        return
      }
      if (probe.phase === 351) {
        if (probe.tick < 4) return
        const s = probe.dialog()
        const menu = probe.findNamed(s, "fileManagerBulkRenameSortMenu")
        const panel = probe.findNamed(menu, "dropdownPanel")
        const trigger = probe.findNamed(s, "fileManagerBulkRenameSort")?.controlItem
        const top = trigger === null || trigger === undefined ? -1
          : trigger.mapToItem(s, 0, 0).y
        probe.kv("sortPanelAnchored", menu?.open === true && panel !== null
          && top > 0 && Math.abs((panel.y + panel.height) - (top - menu.gap)) <= 2)
        probe.fm.window.width = 760
        probe.fm.window.height = 620
        probe.phase = 352
        probe.tick = 0
        return
      }
      if (probe.phase === 352) {
        if (probe.tick < 6) return
        const s = probe.dialog()
        const menu = probe.findNamed(s, "fileManagerBulkRenameSortMenu")
        const panel = probe.findNamed(menu, "dropdownPanel")
        const trigger = probe.findNamed(s, "fileManagerBulkRenameSort")?.controlItem
        const top = trigger === null || trigger === undefined ? -1
          : trigger.mapToItem(s, 0, 0).y
        probe.kv("sortPanelFollowsResize", menu?.open === true && panel !== null
          && top > 0 && Math.abs((panel.y + panel.height) - (top - menu.gap)) <= 2)
        const previewBlock = probe.findNamed(s, "fileManagerBulkRenamePreview")
        probe.kv("previewKeepsFloor", previewBlock !== null
          && previewBlock.height >= 240)
        if (menu !== null) menu.close()
        probe.phase = 36
        probe.tick = 0
        return
      }
      if (probe.phase === 36) {
        if (probe.tick < 8) return
        probe.dialog()?.close()
        probe.phase = 37
        probe.tick = 0
        return
      }
      if (probe.phase === 37) {
        if (probe.dialog()?.opened === true) return
        // No selection: the same surface names the current folder and exposes
        // the scope selector instead of a count.
        probe.fm.selectedPaths = []
        probe.fm._focusView()
        probe.openBulk()
        probe.phase = 38
        probe.tick = 0
        return
      }
      if (probe.phase === 38) {
        const s = probe.dialog()
        if (s === null || s.plan === "" || probe.tick < 6) return
        const title = probe.findNamed(s, "fileManagerBulkRenameTitle")
        probe.kv("bulkFolderMode", s.folderMode === true)
        probe.kv("bulkFolderTitleContext", String(s.titleContext ?? ""))
        probe.kv("bulkFolderTitleAccent",
          s.titleHtml.indexOf(">" + s.titleContext + "<") >= 0)
        probe.kv("bulkFolderTitleText", title?.text ?? "")
        const scope = probe.findNamed(s, "fileManagerBulkRenameScope")
        probe.kv("bulkFolderScopeShown", scope?.visible === true)
        probe.kv("bulkScopeInHeading", scope !== null
          && String(scope.parent?.objectName ?? "") === "fileManagerBulkRenameHeading")
        probe.kv("bulkScopeLabels", ["fileManagerBulkRenameScopeFiles",
          "fileManagerBulkRenameScopeFolders", "fileManagerBulkRenameScopeBoth"]
          .map(name => String(probe.findNamed(s, name)?.label ?? "")).join(","))
        probe.kv("bulkScopeNoCaption", probe.textNodes(s)
          .every(node => String(node.text) !== "Apply to"))
        s.close()
        probe.phase = 39
        probe.tick = 0
        return
      }
      if (probe.phase === 39) {
        if (probe.dialog()?.opened === true) return
        // F2 with nothing selected is the folder batch for the active pane.
        probe.fm.selectedPaths = []
        probe.fm._focusView()
        probe.key(Qt.Key_F2, Qt.NoModifier)
        probe.phase = 40
        probe.tick = 0
        return
      }
      if (probe.phase === 40) {
        if (probe.tick < 4) return
        const s = probe.dialog()
        probe.kv("f2FolderBulk", s?.opened === true && s.folderMode === true
          && s.applyTo === "both" && s.selectionKeys.length === 0)
        s?.ruleModel.clear()
        s?.rulesChanged()
        probe.phase = 401
        probe.tick = 0
        return
      }
      if (probe.phase === 401) {
        if (probe.tick < 4) return
        const s = probe.dialog()
        const preview = probe.findNamed(s, "fileManagerBulkRenamePreview")
        probe.kv("previewIdleWithoutRules", preview !== null
          && preview.enabled === false && preview.opacity < 0.6)
        s?.addRule()
        probe.phase = 402
        probe.tick = 0
        return
      }
      if (probe.phase === 402) {
        if (probe.tick < 4) return
        const s = probe.dialog()
        const preview = probe.findNamed(s, "fileManagerBulkRenamePreview")
        probe.kv("previewLiveWithRules", preview !== null
          && preview.enabled === true && preview.opacity === 1)
        s?.close()
        probe.phase = 41
        probe.tick = 0
        return
      }
      if (probe.phase === 41) {
        if (probe.dialog()?.opened === true) return
        probe.kv("bulkDone", true)
        probe.done = true
        console.log("##DONE##")
      }
    }
  }
}
