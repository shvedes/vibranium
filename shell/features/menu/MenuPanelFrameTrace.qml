pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import QtQuick as QQ
import Vibranium.Common.Ui 1.0

// Diagnostic frame samplers for the menu card, split from MenuPanel along
// the selection/focus telemetry boundary. Nothing here writes selection,
// focus or geometry: both samplers only read the live panel and emit trace
// records when the debug verbs arm them. The panel owns deepFrames,
// deepPhase, deepArmed and its height/y; this object owns the sampling
// timers and the snapshot functions.
Item {
  id: root

  required property var panel
  required property var list
  required property var listBox
  required property var filterBar

  function _deepNum(v) {
    return Math.round(Number(v || 0) * 10) / 10
  }

  function _deepRow(r, depth) {
    if (!r || depth > 5) return null
    const gv = r.isGroup && r._groupView ? r._groupView : null
    const kids = []
    const repeater = gv ? gv.childrenRepeater : null
    if (repeater) {
      for (let i = 0; i < repeater.count; i++) {
        const it = repeater.itemAt(i)
        if (it && it.liveRow) kids.push(_deepRow(it.liveRow, depth + 1))
      }
    }
    return {
      id: r.itm && r.itm.id !== undefined ? String(r.itm.id) : "",
      label: r.itm ? String(r.itm.label ?? "") : "",
      type: r.ptype,
      idx: r.index !== undefined ? r.index : -1,
      y: panel._deepNum(r.y), h: panel._deepNum(r.height),
      settled: panel._deepNum(r.settledHeight),
      barH: panel._deepNum(r.nestedBarH),
      barSettled: panel._deepNum(r.nestedSettledBarH),
      expanded: r.expanded === true, dropdown: r.dropdownOpen === true,
      editor: r.editorOpen === true, info: r.infoOpen === true,
      descH: panel._deepNum(r.descSlotH),
      expandH: panel._deepNum(r.expandSlotH),
      optionIndex: r.optionIndex, optionCount: r.optionCount,
      childIndex: r.childIndex,
      childCount: r.groupChildren ? r.groupChildren.length : 0,
      group: gv ? {
        h: panel._deepNum(gv.height),
        natural: panel._deepNum(gv.naturalH),
        viewport: panel._deepNum(gv.viewportH),
        ceiling: panel._deepNum(gv.ceilingH),
        capped: gv.capped === true,
        colH: panel._deepNum(gv.groupCol ? gv.groupCol.height : 0),
        colY: panel._deepNum(gv.groupCol ? gv.groupCol.y : 0),
        barY: panel._deepNum(gv.focusBar ? gv.focusBar.y : 0),
        barH: panel._deepNum(gv.focusBar ? gv.focusBar.height : 0),
        scroll: panel._deepNum(gv.scrollY()),
        overflow: panel._deepNum(gv.overflow),
        box: panel._deepNum(gv.boxNeed),
        push: Math.round(gv.pushProgress * 1000) / 1000
      } : null,
      children: kids
    }
  }

  function deepSnapshot() {
    const rows = []
    for (let i = 0; i < list.count; i++) {
      const it = list.itemAtIndex(i)
      if (it) rows.push(_deepRow(it, 0))
    }
    const n = panel._deepNum
    return {
      t: Date.now() % 1000000,
      phase: panel.deepPhase,
      an: MotionPolicy.enabled,
      base: JSON.parse(panel.probeSnapshot()),
      rows: rows,
      card: {
        h: n(panel.height), listH: n(listBox.height), listY: n(listBox.y),
        filterH: n(filterBar.height), chrome: n(panel.regionChromeH),
        rendered: n(panel.renderedListH), model: n(panel.modelListH),
        claim: n(panel._claimListH), region: n(panel._slotRegionH),
        committed: n(panel._committedListH), hardMax: n(panel.hardMaxHeight),
        max: n(panel.maxHeight), fitPending: panel._fitPending,
        rowsMoving: panel._rowsMoving, transition: panel._transitionActive,
        heightAnimating: panel._heightAnimating,
        viewFade: Math.round(panel.viewFade * 1000) / 1000,
        handoff: Math.round(panel.handoff * 1000) / 1000
      },
      scroll: {
        contentY: n(list.contentY), contentH: n(list.contentHeight),
        maxY: n(list.tableMaxY()), h: n(list.height),
        moving: list.moving, sweeping: list.sweeping,
        animating: list.debugAnimRunning, clip: list.clip
      }
    }
  }

  function deepStart(phase) {
    panel.deepFrames = []
    panel.deepPhase = String(phase || "")
    panel.deepArmed = true
    deepTimer.restart()
    return "deep on"
  }

  function deepMark(phase) {
    panel.deepPhase = String(phase || "")
    return panel.deepPhase
  }

  function deepStop() {
    panel.deepArmed = false
    deepTimer.stop()
    return "deep off"
  }

  function deepFramesJson(from, count) {
    return JSON.stringify(panel.deepFrames.slice(from, from + count))
  }

  QQ.Timer {
    id: deepTimer
    interval: 16
    repeat: true
    running: root.panel.deepArmed
    onTriggered: {
      if (root.panel.deepFrames.length >= root.panel.deepLimit) root.panel.deepFrames.shift()
      root.panel.deepFrames.push(root.panel.deepSnapshot())
    }
  }
  // --- DIAGNOSTIC frame sync (armed only by `debugTrace on`) ---
  // One compact geometry record per display frame while a trace is on. A
  // one-frame jump of the top-level entries shows up here as a single row
  // where cY/cardY/curY/hlY change far more than their neighbours, together
  // with the one-shot flags that were live at that instant.
  Timer {
    interval: 16
    repeat: true
    running: Menu.traceEnabled && Menu.open
    onTriggered: {
      const it = root.list.currentItem
      const hl = root.list.highlightItem
      Menu.trace("frame.sync", {
        t: Date.now() % 100000,
        cY: Math.round(root.list.contentY * 10) / 10,
        cH: Math.round(root.list.contentHeight * 10) / 10,
        vH: Math.round(root.list.height * 10) / 10,
        cardH: Math.round(root.panel.height * 10) / 10,
        cardY: Math.round(root.panel.y * 10) / 10,
        hlY: hl ? Math.round(hl.y * 10) / 10 : -1,
        hlH: hl ? Math.round(hl.height * 10) / 10 : -1,
        curY: it ? Math.round(it.y * 10) / 10 : -1,
        curH: it ? Math.round(it.height * 10) / 10 : -1,
        reg: Math.round(root.panel._slotRegionH * 10) / 10,
        claim: Math.round(root.panel._claimListH * 10) / 10,
        live: Math.round(root.panel._slotRegionH * 10) / 10,
        slot: Menu.slotClosing, nest: root.panel._nestedSeatPending,
        track: root.panel._trackingCloseSeat, pg: root.panel._closePageMode,
        anim: root.list.debugAnimRunning, auto: root.list.autoRevealIndex,
        seatN: Math.round(root.panel._nestedSeatY * 10) / 10,
        seatO: Math.round(root.panel._revealOriginY * 10) / 10
      })

    }
  }
}
