// Benchmark probe: frame cost while typing and scrolling a large document.
//
// The editor is driven through the same paths the UI uses. A typed character
// goes through the page TextEdit's own insert, whose textChanged feeds the
// document update; a scroll is a view.contentY assignment, the same one the
// wheel tween and the minimap make.
//
// Frame intervals are the wall-clock gaps between 16 ms timer ticks. Work that
// overruns its tick delays the next one, so a stalled GUI thread appears as an
// interval above 16 ms. The same typing and scrolling runs are repeated with
// the tab indicators off and on, which isolates their cost.
//
//   bash tests/shell/bench/text-editor-frames.sh
//
// Not a suite: it lives outside suites/ so run-all.sh does not discover it.

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.textEditor

Item {
  id: probe
  width: 1000
  height: 700

  property string path: Quickshell.env("TEXT_EDITOR_BENCH_FILE")
  property string tag: ""
  property string work: "none"
  property int total: 0
  property int tick: 0
  property real lastTickAt: 0
  property var frames: []
  property var ops: []
  property int phase: 0
  property real lineStep: 0
  property real dotRebuildMs: 0
  property int dotCount: 0
  property int typed: 0
  property int scrolled: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  function findItem(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findItem(kids[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function item(name) {
    return probe.findItem(editWin.window ? editWin.window.contentItem : null, name)
  }

  // The large-document editor is a FocusScope around a native TextEdit page.
  // Finding the page instead of calling the wrapper's insert() keeps the
  // measurement on the document-update path a typed key takes.
  function findPage(item) {
    if (item === null || item === undefined) return null
    if (item.textFormat !== undefined && typeof item.text === "string") return item
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) {
      const hit = probe.findPage(kids[i])
      if (hit !== null) return hit
    }
    return null
  }

  function activeText() {
    const input = probe.item("textEditorInput")
    if (input === null || !editWin._useVirtualEditor) return input
    return probe.findPage(input)
  }

  function percentile(values, p) {
    if (values.length === 0) return 0
    const sorted = values.slice().sort(function(a, b) { return a - b })
    const rank = Math.max(1, Math.ceil(p * sorted.length))
    return sorted[Math.min(sorted.length - 1, rank - 1)]
  }

  function totalOf(values) {
    let sum = 0
    for (let i = 0; i < values.length; i++) sum += values[i]
    return sum
  }

  function maxOf(values) {
    let top = 0
    for (let i = 0; i < values.length; i++) {
      if (values[i] > top) top = values[i]
    }
    return top
  }

  function over(values, limit) {
    let count = 0
    for (let i = 0; i < values.length; i++) {
      if (values[i] > limit) count++
    }
    return count
  }

  function timePaint(draw, iterations) {
    const started = Date.now()
    for (let i = 0; i < iterations; i++) draw()
    return (Date.now() - started) / iterations
  }

  function report(name) {
    const frames = probe.frames
    const ops = probe.ops
    probe.kv(name + ".frames", frames.length)
    probe.kv(name + ".p50Ms", probe.percentile(frames, 0.5).toFixed(2))
    probe.kv(name + ".p95Ms", probe.percentile(frames, 0.95).toFixed(2))
    probe.kv(name + ".maxMs", probe.maxOf(frames).toFixed(2))
    probe.kv(name + ".over16", probe.over(frames, 16.9))
    probe.kv(name + ".over33", probe.over(frames, 33))
    probe.kv(name + ".ops", ops.length)
    probe.kv(name + ".opP95Ms", probe.percentile(ops, 0.95).toFixed(2))
    probe.kv(name + ".opMaxMs", probe.maxOf(ops).toFixed(2))
    probe.kv(name + ".busyMs", probe.totalOf(ops).toFixed(0))
    probe.kv(name + ".busyPerOpMs", ops.length === 0 ? "0.000"
      : (probe.totalOf(ops) / ops.length).toFixed(3))
  }

  function typeOnce() {
    const page = probe.activeText()
    if (page === null) return
    const at = Math.min(page.cursorPosition, page.length)
    page.insert(at, "x")
    page.cursorPosition = Math.min(page.length, at + 1)
    probe.typed++
  }

  function scrollOnce() {
    const view = probe.item("textEditorView")
    if (view === null) return
    const maxY = Math.max(0, view.contentHeight - view.height)
    const next = view.contentY + probe.lineStep
    view.contentY = next >= maxY ? 0 : next
    probe.scrolled++
  }

  function resetView() {
    const view = probe.item("textEditorView")
    if (view !== null) view.contentY = 0
    const page = probe.activeText()
    if (page !== null) {
      const at = editWin.lineStartAt(Math.min(12, editWin.lineCount - 1))
      page.cursorPosition = Math.min(page.length, at + 2)
    }
  }

  function start(name, ticks, kind) {
    probe.tag = name
    probe.work = kind
    probe.total = ticks
    probe.tick = 0
    probe.frames = []
    probe.ops = []
    probe.lastTickAt = Date.now()
    clock.start()
  }

  function next() {
    if (probe.phase === 1) {
      probe.start("idle", 60, "none")
      return
    }
    if (probe.phase === 2) {
      editWin.tabIndicators = false
      editWin._tabDots = []
      probe.resetView()
      probe.typed = 0
      probe.start("typing.off", 144, "type")
      return
    }
    if (probe.phase === 3) {
      probe.resetView()
      probe.scrolled = 0
      probe.start("scroll.off", 160, "scroll")
      return
    }
    if (probe.phase === 4) {
      editWin.tabIndicators = true
      const started = Date.now()
      editWin._rebuildTabDots()
      probe.dotRebuildMs = Date.now() - started
      probe.dotCount = editWin._tabDots.length
      probe.resetView()
      probe.typed = 0
      probe.start("typing.on", 144, "type")
      return
    }
    if (probe.phase === 5) {
      probe.resetView()
      editWin._rebuildTabDots()
      const started = Date.now()
      editWin._rebuildTabDots()
      probe.kv("dots.rebuildMs", Date.now() - started)
      probe.kv("dots.count", editWin._tabDots.length)
      probe.resetView()
      probe.scrolled = 0
      probe.start("scroll.on", 160, "scroll")
      return
    }
    // Canvas.Immediate paints at the next scene-graph sync; offscreen has no
    // render loop, so the painter is timed directly at a representative
    // viewport. It runs on the same GUI thread the frame measurement covers.
    const view = probe.item("textEditorView")
    const gutter = probe.item("textEditorLineNumbers")
    const diff = probe.item("textEditorDiffBars")
    if (view !== null) {
      const maxY = Math.max(0, view.contentHeight - view.height)
      view.contentY = Math.round(maxY * 0.4)
    }
    probe.kv("paint.available", gutter !== null && gutter.available)
    probe.kv("paint.gutterMs", probe.timePaint(function() {
      editWin.paintGutter(gutter)
    }, 20).toFixed(3))
    probe.kv("paint.diffMs", probe.timePaint(function() {
      editWin.paintDiffBars(diff)
    }, 20).toFixed(3))
    probe.kv("typed", probe.typed)
    probe.kv("scrolled", probe.scrolled)
    probe.kv("dots.on.rebuildMs", probe.dotRebuildMs)
    probe.kv("dots.on.count", probe.dotCount)
    probe.kv("document.lines", editWin.lineCount)
    probe.kv("document.length", editWin.editor ? editWin.editor.length : -1)
    probe.kv("document.large", editWin._useVirtualEditor)
    console.log("##DONE##")
  }

  function onTick() {
    const now = Date.now()
    if (probe.tick > 0) probe.frames.push(now - probe.lastTickAt)
    probe.lastTickAt = now
    let worked = false
    const started = Date.now()
    if (probe.work === "type" && probe.tick % 18 < 8) {
      probe.typeOnce()
      worked = true
    } else if (probe.work === "scroll" && probe.tick % 40 < 30) {
      probe.scrollOnce()
      worked = true
    }
    if (worked) probe.ops.push(Date.now() - started)
    probe.tick++
    if (probe.tick >= probe.total) {
      clock.stop()
      probe.report(probe.tag)
      probe.phase++
      settleTimer.start()
    }
  }

  Connections {
    target: editWin

    function onFileOpened(openedPath) {
      if (probe.phase !== 0) return
      probe.phase = 1
      probe.kv("file.open", openedPath)
      probe.kv("file.lines", editWin.lineCount)
      probe.kv("file.length", editWin.editor.length)
      probe.kv("file.large", editWin._useVirtualEditor)
      settleTimer.start()
    }
  }

  Timer {
    id: clock
    interval: 16
    repeat: true
    running: false
    onTriggered: probe.onTick()
  }

  Timer {
    id: settleTimer
    interval: 400
    repeat: false
    onTriggered: probe.next()
  }

  Timer {
    interval: 300
    repeat: false
    running: true
    onTriggered: {
      TextEditorApp.visible = true
      editWin.window.visible = true
      probe.lineStep = Math.max(1, editWin.editorLineHeight) * 2
      probe.kv("line.step", probe.lineStep.toFixed(1))
      editWin.openFile(probe.path)
    }
  }

  TextEditorWindow { id: editWin }
}
