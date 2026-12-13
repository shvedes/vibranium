// Probe: the file manager's "Open with" surfaces after the QoL pass.
//
// The suite creates an isolated XDG tree with a probe application (a shell
// script that records its argv), a folder-only application, an unrelated
// application, a NoDisplay entry and enough filler entries to make the picker
// list scroll. VB_FM_OPENWITH_DIR holds two text files and one folder.
//
// This probe drives the real window: the recent group and its ordering, the
// picker title, sections, single-click selection, status bar, scrollbar,
// default-application icon and the persisted history.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe

  width: 1280
  height: 820
  readonly property string fixture: String(Quickshell.env("VB_FM_OPENWITH_DIR") ?? "")
  property var fm: null
  property var picker: null
  property var list: null
  property int phase: 0
  property int ticks: 0
  property string originalPath: ""
  property string betaPath: ""
  property string folderPath: ""
  property var originalTarget: []
  property string noticeBefore: ""
  property int iconWaited: 0
  property bool toolPending: false
  property bool focusGlideMid: false
  property real focusGlideFrom: -1
  property real focusGlideTarget: -1

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function fail(where, error) {
    probe.kv("probe.error", where + ": " + error)
    console.log("##DONE##")
    stateTimer.stop()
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

  function rows() {
    const out = {}
    for (const row of probe.fm.rows) out[String(row.name)] = row
    return out
  }

  function cascadeOf(entry) {
    const raw = entry?.cascade
    if (!raw) return []
    const out = []
    for (let i = 0; i < raw.length; i++) out.push(raw[i])
    return out
  }

  function openWithEntry() {
    for (const entry of probe.fm._menuEntries) {
      if (entry.payload === "openWith") return entry
    }
    return null
  }

  function openEntry() {
    for (const entry of probe.fm._menuEntries) {
      if (entry.payload === "open") return entry
    }
    return null
  }

  function cascadePayloads() {
    const out = []
    for (const child of probe.cascadeOf(probe.openWithEntry()))
      out.push(child.separator === true ? "separator" : String(child.payload ?? ""))
    return out
  }

  function cascadeAppIds() {
    const ids = []
    for (const child of probe.cascadeOf(probe.openWithEntry())) {
      if (child.payload === "openWithApp") ids.push(String(child.appId ?? ""))
    }
    return ids
  }

  function cascadeResolved() {
    const payloads = probe.cascadePayloads()
    return payloads.length > 0 && payloads.indexOf("openWithPending") < 0
  }

  function pickerEntry() {
    for (const child of probe.cascadeOf(probe.openWithEntry())) {
      if (child.payload === "openWithPicker") return child
    }
    return null
  }

  function model() {
    return probe.list ? probe.list.model : null
  }

  function rowIndex(appId) {
    const m = probe.model()
    if (!m) return -1
    for (let i = 0; i < m.count; i++) {
      if (String(m.get(i).appId) === appId) return i
    }
    return -1
  }

  function firstAppRow() {
    const m = probe.model()
    if (!m) return -1
    for (let i = 0; i < m.count; i++) if (m.get(i).header !== true) return i
    return -1
  }

  function appOrdinal(appId) {
    const m = probe.model()
    if (!m) return -1
    for (let i = 0; i < m.count; i++) {
      const row = m.get(i)
      if (row.header !== true && String(row.appId) === appId) return row.appIndex
    }
    return -1
  }

  // The rendered row state the requirement is about: the image URL is the
  // resolved icon, so the glyph must be absent whenever that slot is used.
  function openRowIcons(expectImage) {
    // The menu lives in the surface content, the same tree the picker is found
    // under; the app window wrapper itself does not parent it.
    const rows = probe.findAllNamed(probe.fm.surfaceContent, "contextMenuRow")
      .filter(row => row.visible !== false)
    for (const row of rows) {
      const labels = probe.findAllNamed(row, "contextMenuRowLabel")
      let isOpen = false
      for (const label of labels) {
        if (String(label.text ?? "") === "Open") isOpen = true
      }
      if (!isOpen) continue
      const glyph = probe.findNamed(row, "contextMenuIconGlyph")
      const image = probe.findNamed(row, "contextMenuIconImage")
      return {
        glyph: glyph !== null && glyph.visible === true,
        image: image !== null && image.visible === true,
        present: glyph !== null || image !== null,
        expectImage: expectImage === true,
      }
    }
    return null
  }

  function groupStats() {
    const m = probe.model()
    const out = { recommended: 0, all: 0, duplicate: false, ordered: true, count: 0, headers: 0 }
    if (!m) return out
    const seen = {}
    let sawAll = false
    for (let i = 0; i < m.count; i++) {
      const row = m.get(i)
      if (row.header === true) {
        out.headers++
        continue
      }
      out.count++
      const id = String(row.appId)
      if (seen[id] === true) out.duplicate = true
      seen[id] = true
      if (String(row.group) === "Recommended") {
        if (sawAll) out.ordered = false
        out.recommended++
      } else {
        sawAll = true
        out.all++
      }
    }
    return out
  }

  function sections() {
    // A removed section delegate stays parented until the view recycles it; it
    // is hidden, so only visible headers count as present.
    return probe.findAllNamed(probe.picker, "fileManagerOpenWithSection")
      .filter(item => item.visible !== false)
      .map(item => String(item.section ?? "")).join(",")
  }

  function historyList() {
    const map = FileManagerApp.prefs.recentOpenWith ?? {}
    const list = map["text/plain"]
    return Array.isArray(list) ? list.join(",") : String(list ?? "")
  }

  function launch(appId) {
    probe.fm._launchOpenWith([probe.originalPath], appId, appId)
  }

  function titleText(name) {
    const item = probe.findNamed(probe.picker, name)
    return item ? String(item.text ?? "") : "<missing>"
  }

  Component { id: fmComp; FileManagerWindow {} }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugDisabled = true
    FileManagerApp.setPref("sidebarOpen", false)
    FileManagerApp.setPref("preview", false)
    FileManagerApp.setPref("view", "list")
    FileManagerApp.setPref("startupMode", "path")
    FileManagerApp.setPref("startupPath", probe.fixture)
    try {
      probe.fm = fmComp.createObject(probe, {})
      probe.fm.window.visible = true
      probe.kv("constructed", probe.fm !== null)
    } catch (e) {
      probe.fail("construct", e)
      return
    }
    stateTimer.start()
  }

  Timer {
    id: stateTimer
    interval: 100
    repeat: true
    running: false

    onTriggered: {
      const fm = probe.fm
      try {
        if (!fm) return
        if (++probe.ticks > 260) {
          probe.kv("probe.error", "timeout in phase " + probe.phase)
          console.log("##DONE##")
          stateTimer.stop()
          return
        }
        const content = fm.surfaceContent
        if (probe.phase === 0) {
          if (fm.loading || fm.rows.length !== 4) return
          const byName = probe.rows()
          if (!byName["alpha.txt"] || !byName["beta.txt"] || !byName["tool"]
              || !byName["a folder"]) return
          probe.originalPath = String(byName["alpha.txt"].path)
          probe.betaPath = String(byName["beta.txt"].path)
          probe.folderPath = String(byName["a folder"].path)
          // One uninstalled id proves the menu excludes unavailable history.
          FileManagerApp.setPref("recentOpenWith", {"text/plain": [
            "vb-openwith-unrelated.desktop", "vb-openwith-probe.desktop",
            "vb-openwith-late.desktop"]})
          fm.selectedPaths = [probe.originalPath]
          fm._openRowMenu(byName["alpha.txt"], Qt.point(140, 140))
          const entry = probe.openWithEntry()
          probe.kv("menuHasOpenWith", entry !== null && entry.label === "Open with")
          probe.kv("cascadeKeepsPicker", probe.cascadePayloads().indexOf("openWithPicker") >= 0)
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          if (!probe.cascadeResolved()) return
          const ids = probe.cascadeAppIds()
          probe.kv("cascadeRecentsFirst", ids.slice(0, 2).join(",")
            === "vb-openwith-unrelated.desktop,vb-openwith-probe.desktop")
          probe.kv("cascadeRecentsExcludeUnavailable",
            ids.indexOf("vb-openwith-late.desktop") < 0)
          // The probe is both recent and compatible; it must appear once.
          probe.kv("cascadeRecentDeduped",
            ids.filter(id => id === "vb-openwith-probe.desktop").length === 1)
          const payloads = probe.cascadePayloads()
          probe.kv("cascadePayloads", payloads.join(","))
          probe.kv("cascadeAppIds", ids.join(","))
          // Layout contract: recents first, a separator closing the
          // recent group, then any remaining compatible apps, then a
          // separator and the picker entry last. The remaining group is
          // legitimately empty when the only compatible application is
          // itself recent (a clean container with no system text/plain
          // applications) — then the two separators are one and the
          // same. Asserting a second group must exist pinned the host's
          // installed system applications, not the menu contract.
          const firstSep = payloads.indexOf("separator")
          const lastSep = payloads.lastIndexOf("separator")
          const betweenSeps = payloads.slice(firstSep + 1, lastSep)
          probe.kv("cascadeRecentLayout", ids.slice(0, 2).join(",")
            === "vb-openwith-unrelated.desktop,vb-openwith-probe.desktop"
            && firstSep === 2
            && lastSep >= firstSep
            && payloads[payloads.length - 1] === "openWithPicker"
            && payloads[payloads.length - 2] === "separator"
            && lastSep === payloads.length - 2
            && betweenSeps.every(p => p === "openWithApp")
            && betweenSeps.length === Math.max(0, ids.length - 2))
          const open = probe.openEntry()
          probe.kv("openIconShown", open !== null && String(open.iconSource ?? "") !== ""
            && String(open.icon) === "file")
          probe.picker = probe.findNamed(content, "fileManagerOpenWithPicker")
          probe.kv("pickerExists", probe.picker !== null)
          fm._menuActivated(probe.pickerEntry())
          probe.originalTarget = probe.picker.targetPaths.slice()
          // The target is captured at open; changing the selection now must
          // not move it.
          fm.selectedPaths = [probe.betaPath]
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          const picker = probe.picker
          if (!picker || !picker.opened || picker.rowCount === 0) return
          probe.list = probe.findNamed(content, "fileManagerOpenWithList")
          probe.kv("titleLead", probe.titleText("fileManagerOpenWithTitle").trim())
          probe.kv("titleTarget", probe.titleText("fileManagerOpenWithTarget"))
          probe.kv("titleSuffix", probe.titleText("fileManagerOpenWithSuffix"))
          const targetItem = probe.findNamed(picker, "fileManagerOpenWithTarget")
          probe.kv("titleAccent", targetItem !== null
            && String(targetItem.color) === String(Ui.solid("accent")))
          probe.kv("pickerTargetPreserved", picker.targetPaths.length === 1
            && typeof picker.targetPaths[0] === "object"
            && String(picker.targetPaths[0].path ?? "") === probe.originalPath
            && probe.originalTarget.length === 1
            && String(probe.originalTarget[0]?.path ?? "") === probe.originalPath)
          const stats = probe.groupStats()
          probe.kv("pickerInventory", stats.count)
          probe.kv("pickerShowsFixtures", probe.rowIndex("vb-openwith-probe.desktop") >= 0
            && probe.rowIndex("vb-openwith-filler-24.desktop") >= 0
            && probe.rowIndex("vb-openwith-hidden.desktop") < 0)
          const firstApp = probe.firstAppRow()
          probe.kv("recommendedFirst", firstApp >= 0
            && probe.model().get(firstApp).group === "Recommended"
            && String(probe.model().get(firstApp).appId) === "vb-openwith-probe.desktop")
          probe.kv("recommendedCount", stats.recommended === picker.recommended.length
            && stats.recommended >= 1)
          probe.kv("groupsOrdered", stats.ordered && !stats.duplicate
            && stats.recommended + stats.all === stats.count)
          probe.kv("headingRows", stats.headers === 2)
          const scroll = probe.findNamed(picker, "fileManagerOpenWithScroll")
          probe.kv("scrollVisible", scroll !== null && scroll.visible)
          probe.kv("scrollBound", scroll !== null && scroll.flickable === probe.list)
          probe.kv("scrollGeometry", scroll !== null && probe.list !== null
            && Math.abs(scroll.height - (probe.list.height - 16)) < 1)
          const region = probe.findNamed(picker, "fileManagerOpenWithListRegion")
          probe.kv("scrollGutterReserved", region !== null && scroll !== null
            && Math.abs(probe.list.width - (region.width - picker.scrollGutter)) < 1
            && scroll.x >= probe.list.x + probe.list.width - 0.5
            && scroll.x + scroll.width <= region.width + 1)
          const appRows = probe.findAllNamed(picker, "fileManagerOpenWithRow")
          const headerRows = probe.findAllNamed(picker, "fileManagerOpenWithSection")
            .filter(item => item.visible !== false)
          probe.kv("uniformRowHeights", appRows.length > 0
            && appRows.every(item => Math.round(item.height) === 40)
            && headerRows.every(item => Math.round(item.height) === 40))
          const headingTitles = probe.findAllNamed(picker, "fileManagerSettingsSectionTitle")
          const headingRules = probe.findAllNamed(picker, "fileManagerSettingsSectionRule")
          probe.kv("headingShared", headingTitles.length >= 1 && headingRules.length >= 1
            && String(headingTitles[0].text) === "Recommended")
          const search = probe.findNamed(picker, "fileManagerOpenWithSearch")
          const titleBlock = probe.findNamed(picker, "fileManagerOpenWithTitleRow")
          probe.kv("searchGap", search !== null && titleBlock !== null
            && search.y - (titleBlock.y + titleBlock.height) >= Ui.m - 0.5)
          const searchAt = search !== null ? search.mapToItem(picker, 0, 0).x : -1
          const listAt = probe.list !== null ? probe.list.mapToItem(picker, 0, 0).x : -1
          probe.kv("searchMatchesList", search !== null && probe.list !== null
            && Math.abs(search.width - probe.list.width) < 0.5
            && Math.abs(searchAt - listAt) < 0.5
            && Math.abs((searchAt + search.width)
              - (listAt + probe.list.width)) < 0.5)
          probe.kv("statusHeight", String(probe.findNamed(picker,
            "fileManagerOpenWithStatus")?.height ?? ""))
          probe.kv("statusInfo", probe.titleText("fileManagerOpenWithStatusInfo"))
          probe.kv("statusCountMatches", probe.titleText("fileManagerOpenWithStatusCount")
            === stats.count + " applications")
          // The scroll position must not change the content geometry: a moving
          // estimate is what re-clamps contentY and interrupts motion.
          const heightAtTop = Math.round(probe.list.contentHeight)
          const exactHeight = probe.list.count * 40
          probe.list.contentY = 60
          const heightAt60 = Math.round(probe.list.contentHeight)
          const originAt60 = Math.round(probe.list.originY)
          probe.list.contentY = 400
          const heightAt400 = Math.round(probe.list.contentHeight)
          const originAt400 = Math.round(probe.list.originY)
          probe.list.contentY = 0
          const heightBack = Math.round(probe.list.contentHeight)
          probe.kv("scrollHeightExact", Math.abs(heightAtTop - exactHeight) <= 1)
          probe.kv("scrollGeometryStable", heightAtTop === heightAt60
            && heightAt60 === heightAt400 && heightBack === heightAtTop)
          probe.kv("scrollOriginStable", originAt60 === 0 && originAt400 === 0
            && Math.round(probe.list.originY) === 0)
          // Keyboard coverage runs after the geometry sample so its focused-row
          // reveal cannot change what the scroll measurement sees.
          // The list owns the keyboard on open; the field waits for a character.
          probe.kv("searchUnfocusedOnOpen", search !== null && search.focused === false)
          picker.currentIndex = 0
          const tabEvent = { key: Qt.Key_Tab, modifiers: 0, text: "", accepted: false }
          picker._keyPressed(tabEvent)
          probe.kv("tabCyclesNext", tabEvent.accepted && picker.currentIndex === 1)
          let ordinalRow = null
          for (let i = 0; i < probe.model().count; i++) {
            const row = probe.model().get(i)
            if (row.header !== true && row.appIndex === picker.currentIndex) ordinalRow = row
          }
          probe.kv("tabSkipsHeadings", ordinalRow !== null && ordinalRow.header !== true)
          picker.currentIndex = picker.rowCount - 1
          const wrapEvent = { key: Qt.Key_Tab, modifiers: 0, text: "", accepted: false }
          picker._keyPressed(wrapEvent)
          probe.kv("tabWrapsForward", wrapEvent.accepted && picker.currentIndex === 0)
          const backEvent = { key: Qt.Key_Backtab, modifiers: Qt.ShiftModifier,
            text: "", accepted: false }
          picker._keyPressed(backEvent)
          probe.kv("tabWrapsBackward", backEvent.accepted
            && picker.currentIndex === picker.rowCount - 1)
          // Type-to-search applies the first character and only then takes the
          // caret, so the key that started the search is not lost.
          const typeEvent = { key: Qt.Key_V, modifiers: 0, text: "v", accepted: false }
          picker._keyPressed(typeEvent)
          probe.kv("typeToSearchFocus", typeEvent.accepted && picker.query === "v"
            && search.input.text === "v" && search.focused === true)
          const shortcutEvent = { key: Qt.Key_V, modifiers: Qt.ControlModifier,
            text: "v", accepted: false }
          picker._keyPressed(shortcutEvent)
          probe.kv("typeToSearchIgnoresShortcuts", !shortcutEvent.accepted
            && picker.query === "v")
          search.clear()
          picker.query = ""
          picker._filter()
          picker.currentIndex = 0
          probe.phase = 24
          return
        }
        if (probe.phase === 24) {
          const bar = probe.findNamed(picker, "fileManagerOpenWithFocus")
          const from = picker.currentRowIndex * 40 + 1
          if (bar === null || Math.abs(bar.y - from) > 0.5) return
          // Arm real motion for this one observation: the rest of the probe
          // runs with animations collapsed for deterministic state checks.
          MotionPolicy.debugDisabled = false
          MotionPolicy.debugForceOn = true
          // Sample the short focus tween instead of stepping over it.
          stateTimer.interval = 16
          probe.focusGlideFrom = from
          picker.currentIndex = 2
          probe.focusGlideTarget = picker.currentRowIndex * 40 + 1
          probe.focusGlideMid = false
          probe.phase = 25
          return
        }
        if (probe.phase === 25) {
          const bar = probe.findNamed(picker, "fileManagerOpenWithFocus")
          if (bar === null) return
          if (bar.y > probe.focusGlideFrom + 0.5
              && bar.y < probe.focusGlideTarget - 0.5)
            probe.focusGlideMid = true
          if (Math.abs(bar.y - probe.focusGlideTarget) > 0.5) return
          probe.kv("focusGlide", probe.focusGlideMid)
          stateTimer.interval = 100
          MotionPolicy.debugForceOn = false
          MotionPolicy.debugDisabled = true
          picker.query = "vb filler 01"
          picker._filter()
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          const stats = probe.groupStats()
          const firstApp = probe.firstAppRow()
          probe.kv("filteredAllGroup", stats.count === 1 && firstApp >= 0
            && probe.model().get(firstApp).group === "All applications")
          probe.kv("sectionAll", probe.sections())
          const filteredTab = { key: Qt.Key_Tab, modifiers: 0, text: "", accepted: false }
          probe.picker._keyPressed(filteredTab)
          probe.kv("tabRespectsFilter", filteredTab.accepted
            && probe.picker.currentIndex === 0 && probe.picker.rowCount === 1)
          probe.picker.query = "vb openwith probe"
          probe.picker._filter()
          probe.phase = 4
          return
        }
        if (probe.phase === 4) {
          const stats = probe.groupStats()
          const firstApp = probe.firstAppRow()
          probe.kv("filteredRecommendedGroup", stats.count === 1 && firstApp >= 0
            && probe.model().get(firstApp).group === "Recommended")
          probe.kv("sectionRecommended", probe.sections())
          probe.picker.query = "zzzz-no-such-app"
          probe.picker._filter()
          probe.phase = 5
          return
        }
        if (probe.phase === 5) {
          const state = probe.findNamed(content, "fileManagerOpenWithState")
          probe.kv("emptyStateAfterQuery", probe.picker.rowCount === 0
            && state !== null && state.visible
            && String(state.text) === "No applications match this search")
          probe.picker.query = ""
          probe.picker._filter()
          probe.phase = 6
          return
        }
        if (probe.phase === 6) {
          const picker = probe.picker
          probe.kv("filterRestores", picker.rowCount > 20)
          picker.currentIndex = 0
          picker._move(-1)
          probe.kv("keyboardClamps", picker.currentIndex === 0)
          const modelAt = probe.rowIndex("vb-openwith-filler-01.desktop")
          const at = probe.appOrdinal("vb-openwith-filler-01.desktop")
          probe.kv("clickRowFound", modelAt >= 0 && at >= 0)
          picker._click(modelAt)
          probe.kv("singleClickSelects", picker.opened && picker.currentIndex === at)
          probe.phase = 7
          return
        }
        if (probe.phase === 7) {
          const picker = probe.picker
          picker._click(probe.rowIndex("vb-openwith-filler-01.desktop"))
          probe.kv("singleClickConfirms", !picker.opened)
          probe.phase = 8
          return
        }
        if (probe.phase === 8) {
          if (probe.historyList()
              !== "vb-openwith-filler-01.desktop,vb-openwith-unrelated.desktop,vb-openwith-probe.desktop") return
          probe.kv("historyAfterPickerLaunch", true)
          probe.kv("successfulLaunchQuiet", String(fm.notice ?? "") === "")
          probe.phase = 9
          probe.launch("vb-openwith-filler-02.desktop")
          return
        }
        if (probe.phase === 9) {
          if (probe.historyList()
              !== "vb-openwith-filler-02.desktop,vb-openwith-filler-01.desktop,vb-openwith-unrelated.desktop") return
          probe.kv("historyEvictsOldest", true)
          probe.phase = 10
          probe.launch("vb-openwith-filler-03.desktop")
          return
        }
        if (probe.phase === 10) {
          if (probe.historyList()
              !== "vb-openwith-filler-03.desktop,vb-openwith-filler-02.desktop,vb-openwith-filler-01.desktop") return
          probe.launch("vb-openwith-filler-01.desktop")
          probe.phase = 11
          return
        }
        if (probe.phase === 11) {
          if (probe.historyList()
              !== "vb-openwith-filler-01.desktop,vb-openwith-filler-03.desktop,vb-openwith-filler-02.desktop") return
          probe.kv("historyMovesReusedToTop", true)
          const byName = probe.rows()
          fm.selectedPaths = [probe.originalPath]
          fm._openRowMenu(byName["alpha.txt"], Qt.point(160, 160))
          probe.phase = 12
          return
        }
        if (probe.phase === 12) {
          if (!probe.cascadeResolved()) return
          probe.kv("menuRecentOrder", probe.cascadeAppIds().slice(0, 3).join(",")
            === "vb-openwith-filler-01.desktop,vb-openwith-filler-03.desktop,vb-openwith-filler-02.desktop")
          const payloads = probe.cascadePayloads()
          const groupAt = payloads.indexOf("separator")
          probe.kv("menuRecentSeparators", groupAt === 3
            && payloads[payloads.length - 1] === "openWithPicker"
            && payloads[payloads.length - 2] === "separator"
            && groupAt < payloads.length - 2)
          fm._closeMenus()
          const byName = probe.rows()
          fm.selectedPaths = [probe.folderPath]
          fm._openRowMenu(byName["a folder"], Qt.point(180, 180))
          probe.phase = 13
          return
        }
        if (probe.phase === 13) {
          if (!probe.cascadeResolved()) return
          const open = probe.openEntry()
          probe.kv("folderIconAbsent", open !== null && String(open.iconSource ?? "") === ""
            && String(open.icon) === "file-folder")
          // A folder has no history for inode/directory: the recent group and
          // its separator are absent, leaving compatible apps and one separator
          // before the picker.
          const folderPayloads = probe.cascadePayloads()
          const onlySeparator = folderPayloads.indexOf("separator")
          probe.kv("emptyRecentsHidden", onlySeparator === folderPayloads.length - 2
            && folderPayloads[0] === "openWithApp"
            && folderPayloads[folderPayloads.length - 1] === "openWithPicker"
            && folderPayloads.indexOf("separator", onlySeparator + 1) < 0)
          fm._closeMenus()
          const byName = probe.rows()
          fm.selectedPaths = [probe.originalPath, probe.folderPath]
          fm._openRowMenu(byName["alpha.txt"], Qt.point(200, 200))
          probe.phase = 14
          return
        }
        if (probe.phase === 14) {
          if (fm._openWithRecord(fm._openWithSignature) === undefined) return
          const open = probe.openEntry()
          let direct = null
          for (const entry of fm._menuEntries) {
            if (entry.payload === "openWithPicker") direct = entry
          }
          // text/plain and inode/directory share no application here, and the
          // primary type is the folder, so the record has nothing to cascade.
          probe.kv("mixedIconAbsent", open !== null && String(open.iconSource ?? "") === ""
            && String(open.icon) === "file" && direct !== null
            && probe.openWithEntry() === null)
          fm._closeMenus()
          const byName = probe.rows()
          fm.selectedPaths = [probe.originalPath, probe.betaPath]
          fm._openRowMenu(byName["alpha.txt"], Qt.point(220, 220))
          probe.phase = 15
          return
        }
        if (probe.phase === 15) {
          if (!probe.cascadeResolved()) return
          const open = probe.openEntry()
          probe.kv("multiFileIconShown", open !== null
            && String(open.iconSource ?? "") !== "")
          fm._closeMenus()
          const byName = probe.rows()
          fm.selectedPaths = [probe.originalPath, String(byName["tool"].path)]
          fm._openRowMenu(byName["alpha.txt"], Qt.point(240, 240))
          probe.phase = 16
          return
        }
        if (probe.phase === 16) {
          if (!probe.cascadeResolved()) return
          const open = probe.openEntry()
          probe.kv("differentFilesIconAbsent", open !== null
            && String(open.iconSource ?? "") === "" && String(open.icon) === "file")
          fm._closeMenus()
          const byName = probe.rows()
          fm._openOpenWithPicker([byName["alpha.txt"], byName["beta.txt"]], "main")
          probe.phase = 17
          return
        }
        if (probe.phase === 17) {
          const picker = probe.picker
          if (!picker || !picker.opened || picker.rowCount === 0) return
          probe.kv("multiTitle", probe.titleText("fileManagerOpenWithTarget") === "2 items")
          picker.targetLabel = "a-very-long-file-name-" + "x".repeat(180) + ".txt"
          const lead = probe.findNamed(picker, "fileManagerOpenWithTitle")
          const target = probe.findNamed(picker, "fileManagerOpenWithTarget")
          const tail = probe.findNamed(picker, "fileManagerOpenWithSuffix")
          const row = probe.findNamed(picker, "fileManagerOpenWithTitleRow")
          probe.kv("longTitleElides", target !== null
            && String(target.elide) === String(Text.ElideMiddle))
          probe.kv("longTitleFits", target !== null && lead !== null && tail !== null
            && row !== null && lead.width + target.width + tail.width <= row.width + 1)
          picker.targetLabel = "2 items"
          picker.query = "vb openwith"
          picker._filter()
          probe.phase = 18
          return
        }
        if (probe.phase === 18) {
          const picker = probe.picker
          if (!picker || !picker.opened || picker.rowCount < 3) return
          const stats = probe.groupStats()
          probe.kv("searchBothGroups", probe.sections() === "Recommended,All applications"
            && stats.recommended >= 1 && stats.all >= 2)
          probe.noticeBefore = String(fm.notice ?? "")
          picker.close()
          fm._launchOpenWith([probe.originalPath], "vb-openwith-missing.desktop", "Missing App")
          probe.phase = 19
          return
        }
        if (probe.phase === 19) {
          if (!fm.noticeError) return
          probe.kv("launchFailureNoticed", String(fm.notice ?? "") !== ""
            && fm.noticeError === true)
          const byName = probe.rows()
          probe.iconWaited = 0
          fm.selectedPaths = [probe.originalPath]
          fm._openRowMenu(byName["alpha.txt"], Qt.point(260, 260))
          probe.phase = 20
          return
        }
        if (probe.phase === 20) {
          if (!probe.cascadeResolved()) return
          const state = probe.openRowIcons(true)
          // A themed image decodes asynchronously: the glyph is already gone
          // (the URL is authoritative), but wait briefly for the paint.
          if (state !== null && !state.image && !state.glyph && probe.iconWaited < 20) {
            probe.iconWaited += 1
            return
          }
          probe.kv("openIconSingle", state !== null && state.present
            && state.image === true && state.glyph === false)
          const byName = probe.rows()
          fm._closeMenus()
          fm.selectedPaths = [probe.folderPath]
          fm._openRowMenu(byName["a folder"], Qt.point(280, 280))
          probe.phase = 21
          return
        }
        if (probe.phase === 21) {
          if (!probe.cascadeResolved()) return
          const state = probe.openRowIcons(false)
          probe.kv("folderIconSingle", state !== null && state.present
            && state.glyph === true && state.image === false)
          // A file with no compatible and no recent application: the cascade
          // is replaced by the picker action at the root of the menu.
          fm._closeMenus()
          const byName = probe.rows()
          fm.selectedPaths = [String(byName["tool"].path)]
          fm._openRowMenu(byName["tool"], Qt.point(300, 300))
          // The first frame is the pending cascade; the reply must replace it
          // with the direct action rather than only filling its children.
          probe.toolPending = probe.openWithEntry() !== null
          probe.phase = 22
          return
        }
        if (probe.phase === 22) {
          const signature = fm._identitySignature(
            fm._openWithTargets([probe.rows()["tool"]], "main"))
          if (fm._openWithRecord(signature) === undefined) return
          let direct = null
          let placeholder = false
          for (const entry of fm._menuEntries) {
            if (entry.payload === "openWithPicker") direct = entry
            if (String(entry.label) === "No compatible applications") placeholder = true
          }
          probe.kv("directPickerFallback", direct !== null && direct.label === "Open in"
            && direct.cascade === undefined && !placeholder
            && probe.openWithEntry() === null && probe.toolPending)
          // A valid desktop id is an application even while its display name
          // and icon are still unresolved.
          probe.kv("unresolvedMetadataIsNotEmpty",
            fm._openWithHasApps({ apps: [{ id: "vb-openwith-probe.desktop" }],
              recentApps: [] }))
          if (direct !== null) fm._menuActivated(direct)
          probe.phase = 23
          return
        }
        if (probe.phase === 23) {
          const picker = probe.picker
          if (!picker || !picker.opened) return
          probe.kv("directPickerOpened", picker.opened && picker.targetPaths.length === 1
            && typeof picker.targetPaths[0] === "object"
            && String(picker.targetPaths[0].path ?? "") === String(probe.rows()["tool"].path))
          picker.close()
          console.log("##DONE##")
          stateTimer.stop()
        }
      } catch (e) {
        probe.fail("phase" + probe.phase, e)
      }
    }
  }
}
