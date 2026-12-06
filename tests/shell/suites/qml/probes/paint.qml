// Probe: the real Paint surface and window, headlessly.
//
// The surface lives in a normal offscreen Window so its Canvas actually
// paints. The probe drives real pointer functions, saves the result in all
// four formats and reads pixels back through the picker tool, which is the
// same code path the user's eyedropper takes. The companion suite owns the
// expected files and colors.

import QtQuick
import Quickshell
import Quickshell.Io
import qs.common
import qs.features.apps.paint

Item {
  id: probe
  width: 900
  height: 700

  property int phase: 0
  property string failure: ""
  property string picked: ""
  property string projectImage: ""
  property string shapeKind: ""
  property var shapeDoc: null
  property var shapeRectSaved: null
  property var shapePixels: null
  property int shapeDiff: -1
  property var sprayRectSaved: null
  property var sprayPixels: null
  property int sprayDiff: -1
  property int changedCount: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function fail(where, error) {
    if (probe.failure === "") probe.failure = where + ": " + (error && error.message ? error.message : error)
  }

  Window {
    id: host
    width: 640
    height: 480
    visible: true

    PaintSurface {
      id: surface

      anchors.fill: parent
      docWidth: 64
      docHeight: 48
      tool: "brush"
      ink: "#ff0000"
      brushSize: 4
      paper: "#f9fafb"
      onPicked: function(color) { probe.picked = color }
    }

    Connections {
      target: surface
      function onChanged() { probe.changedCount++ }
    }
  }

  PaintWindow { id: paintWin }

  function drawStroke() {
    surface.zoomReset()
    const ox = surface.offsetX
    const oy = surface.offsetY
    surface.beginAt(ox + 10, oy + 10, false)
    surface.moveTo(ox + 50, oy + 30, false)
    surface.moveTo(ox + 20, oy + 40, false)
    surface.endAt(ox + 20, oy + 40, false)
  }

  function saveAll() {
    kv("save.png", surface.saveTo(Quickshell.env("PAINT_TEST_PNG")))
    kv("save.jpg", surface.saveTo(Quickshell.env("PAINT_TEST_JPG")))
    kv("save.webp", surface.saveTo(Quickshell.env("PAINT_TEST_WEBP")))
    kv("save.ppm", surface.saveTo(Quickshell.env("PAINT_TEST_PPM")))
  }

  function pickerAt(x, y) {
    probe.picked = ""
    surface.tool = "picker"
    surface.zoomReset()
    surface.beginAt(surface.offsetX + x, surface.offsetY + y, false)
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

  function pixelDiff(a, b) {
    if (a === null || b === null || a.length !== b.length) return -1
    let diff = 0
    for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) diff++
    return diff
  }

  // Drive one shape with the same press/move/release path as the pointer. The
  // preview's crop is captured before release so the committed art can be
  // compared with it pixel for pixel afterwards. The intermediate move
  // reproduces a live drag.
  function startShape(kind, x0, y0, x1, y1) {
    probe.shapeKind = kind
    probe.shapeDoc = { x0: x0, y0: y0, x1: x1, y1: y1 }
    probe.shapeDiff = -1
    surface.tool = kind
    surface.ink = "#0000ff"
    surface.brushSize = 4
    surface.resetDocument()
    surface.zoomReset()
    surface.beginAt(surface.offsetX + x0, surface.offsetY + y0, false)
    surface.moveTo(surface.offsetX + (x0 + x1) / 2,
      surface.offsetY + (y0 + y1) / 2, false)
    surface.moveTo(surface.offsetX + x1, surface.offsetY + y1, false)
  }

  function captureShape() {
    const preview = probe.findItem(surface, "paintShapePreview")
    const rect = surface.shapeRect
    probe.shapeRectSaved = { x: rect.x, y: rect.y, w: rect.w, h: rect.h }
    const pixels = preview.getContext("2d")
      .getImageData(0, 0, preview.width, preview.height).data
    probe.shapePixels = new Array(pixels.length)
    for (let i = 0; i < pixels.length; i++) probe.shapePixels[i] = pixels[i]
    kv("shape." + probe.shapeKind + ".previewWidth", preview.width)
    kv("shape." + probe.shapeKind + ".previewVisible", preview.visible)
    kv("shape." + probe.shapeKind + ".previewOpacity", preview.opacity)
    kv("shape." + probe.shapeKind + ".previewRect", JSON.stringify(rect))
    let minX = preview.width, minY = preview.height, maxX = -1, maxY = -1
    for (let y = 0; y < preview.height; y++) {
      for (let x = 0; x < preview.width; x++) {
        if (probe.shapePixels[(y * preview.width + x) * 4 + 3] === 0) continue
        if (x < minX) minX = x
        if (y < minY) minY = y
        if (x > maxX) maxX = x
        if (y > maxY) maxY = y
      }
    }
    const docX = rect.x + minX
    const docY = rect.y + minY
    kv("shape." + probe.shapeKind + ".pixelBounds",
      JSON.stringify({ x: docX, y: docY, w: maxX - minX + 1, h: maxY - minY + 1 }))
    // A shape must fill the dragged box, not the box's lower-right quadrant.
    // The old ellipse passed its center and half-size to Qt's bounding-box
    // ellipse API, so its visible top-left started at the box center.
    kv("shape." + probe.shapeKind + ".anchored",
      docX <= rect.x + 3 && docY <= rect.y + 3
        && rect.x + maxX >= rect.x + rect.w - 4
        && rect.y + maxY >= rect.y + rect.h - 4)
    surface.endAt(surface.offsetX + probe.shapeDoc.x1,
      surface.offsetY + probe.shapeDoc.y1, false)
  }

  function compareShape() {
    const art = probe.findItem(surface, "paintArtCanvas")
    const rect = probe.shapeRectSaved
    const pixels = art.getContext("2d")
      .getImageData(rect.x, rect.y, rect.w, rect.h).data
    const committed = new Array(pixels.length)
    for (let i = 0; i < pixels.length; i++) committed[i] = pixels[i]
    probe.shapeDiff = probe.pixelDiff(probe.shapePixels, committed)
    const preview = probe.findItem(surface, "paintShapePreview")
    kv("shape." + probe.shapeKind + ".pixelDiff", probe.shapeDiff)
    kv("shape." + probe.shapeKind + ".previewCleared", preview.opacity < 0.001)
    kv("shape." + probe.shapeKind + ".undoDepth", surface.undoDepth)
  }

  Timer {
    interval: 220
    running: true
    repeat: false
    onTriggered: {
      try {
        kv("surface.available", surface.available !== undefined ? surface.available : "n/a")
        kv("surface.renderAvailable", surface.children.length > 0)
        kv("surface.zoom", surface.zoom)
        probe.drawStroke()
        stepTimer.start()
      } catch (error) {
        probe.fail("draw", error)
        console.log("##DONE##")
      }
    }
  }

  Timer {
    id: stepTimer
    interval: 180
    running: false
    repeat: false
    onTriggered: {
      try {
        if (probe.phase === 0) {
          probe.phase = 1
          kv("surface.canUndo.afterStroke", surface.canUndo)
          probe.saveAll()
          probe.pickerAt(10, 10)
          stepTimer.start()
          return
        }
        if (probe.phase === 1) {
          probe.phase = 2
          kv("pick.ink", probe.picked)
          surface.paper = "#101012"
          stepTimer.start()
          return
        }
        if (probe.phase === 2) {
          probe.phase = 3
          probe.pickerAt(60, 6)
          stepTimer.start()
          return
        }
        if (probe.phase === 3) {
          probe.phase = 4
          kv("pick.paper", probe.picked)
          surface.undo()
          stepTimer.start()
          return
        }
        if (probe.phase === 4) {
          probe.phase = 5
          kv("surface.canRedo.afterUndo", surface.canRedo)
          probe.pickerAt(10, 10)
          stepTimer.start()
          return
        }
        if (probe.phase === 5) {
          probe.phase = 6
          kv("pick.afterUndo", probe.picked)
          surface.redo()
          stepTimer.start()
          return
        }
        if (probe.phase === 6) {
          probe.phase = 7
          probe.pickerAt(10, 10)
          stepTimer.start()
          return
        }
        if (probe.phase === 7) {
          probe.phase = 8
          kv("pick.afterRedo", probe.picked)
          surface.zoomReset()
          surface.tool = "fill"
          surface.ink = "#00ff00"
          surface.beginAt(surface.offsetX + 60, surface.offsetY + 6, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 8) {
          probe.phase = 9
          probe.pickerAt(60, 6)
          stepTimer.start()
          return
        }
        if (probe.phase === 9) {
          probe.phase = 10
          kv("pick.afterFill", probe.picked)
          paintWin.setThemeMode("dark")
          kv("window.dark", paintWin.dark)
          kv("window.paper", paintWin.paper)
          kv("window.toolLabel", paintWin.toolLabel)
          kv("window.defaultWidth", paintWin.defaultSize.width)
          kv("window.defaultHeight", paintWin.defaultSize.height)
          kv("facade.tag", PaintApp.tag)
          kv("facade.visible.before", PaintApp.visible)
          kv("facade.new", PaintApp.newDocument(320, 200))
          kv("facade.visible.after", PaintApp.visible)
          stepTimer.start()
          return
        }
        if (probe.phase === 10) {
          probe.phase = 11
          kv("facade.controller", PaintApp.controller !== null)
          // The offscreen platform has no primary screen, which is the gate
          // the controller shares with Canvas; release it so the pending
          // request can be applied here.
          if (PaintApp.controller) PaintApp.controller._started = true
          stepTimer.start()
          return
        }
        if (probe.phase === 11) {
          probe.phase = 12
          kv("facade.window", PaintApp.controller && PaintApp.controller.window ? "yes" : "no")
          const facadeWindow = PaintApp.controller ? PaintApp.controller.window : null
          kv("facade.startupToast", facadeWindow ? facadeWindow.toastActive : "no-window")
          kv("facade.docWidth", PaintApp.documentWidth)
          kv("facade.docHeight", PaintApp.documentHeight)
          kv("facade.status", PaintApp.status())
          // Exercise the real FileView-backed project store on the visible
          // standalone holder before the facade closes.
          paintWin.newDocument(64, 48)
          kv("window.newToast", paintWin.toastActive)
          // Clear follows whether there are pixels, not just whether the
          // command can be accepted.
          const clearButton = probe.findItem(paintWin.window.contentItem, "paintClearButton")
          const clearSurface = probe.findItem(paintWin.window.contentItem, "paintSurface")
          kv("clear.blankEnabled", clearButton ? clearButton.enabled : "missing")
          clearSurface.zoomReset()
          clearSurface.tool = "fill"
          clearSurface.ink = "#00ff00"
          clearSurface.beginAt(clearSurface.offsetX + 5, clearSurface.offsetY + 5, false)
          clearSurface.flushArt()
          kv("clear.paintedEnabled", clearButton ? clearButton.enabled : "missing")
          clearSurface.clearCanvas()
          clearSurface.flushArt()
          kv("clear.clearedEnabled", clearButton ? clearButton.enabled : "missing")
          kv("json.save", paintWin.saveProjectTo(Quickshell.env("PAINT_TEST_JSON")))
          kv("json.path", paintWin.currentPath)
          kv("json.load", paintWin.loadProjectFrom(Quickshell.env("PAINT_TEST_JSON")))
          kv("json.width", paintWin.docWidth)
          // Opening a project must not steal the window's dimension binding.
          // New after Open has to resize the surface too.
          paintWin.newDocument(80, 60)
          const windowSurface = probe.findItem(paintWin.window.contentItem, "paintSurface")
          kv("window.newAfterLoadWidth", windowSurface ? windowSurface.docWidth : -1)
          kv("window.newAfterLoadHeight", windowSurface ? windowSurface.docHeight : -1)
          paintWin.newDocument(64, 48)
          kv("facade.close", PaintApp.close())
          kv("facade.visible.closed", PaintApp.visible)
          // Move the standalone surface to a clean sheet for the spray probe.
          surface.tool = "spray"
          surface.ink = "#0000ff"
          surface.brushSize = 16
          surface.resetDocument()
          stepTimer.start()
          return
        }
        if (probe.phase === 12) {
          probe.phase = 13
          kv("surface.sprayTool", surface.tool)
          kv("save.sprayBefore", surface.saveTo(Quickshell.env("PAINT_TEST_SPRAY_BEFORE")))
          surface.zoomReset()
          const ox = surface.offsetX
          const oy = surface.offsetY
          surface.beginAt(ox + 16, oy + 16, false)
          for (let i = 0; i < 10; i++)
            surface.moveTo(ox + 16 + i * 3, oy + 16 + (i % 3) * 5, false)
          surface.endAt(ox + 46, oy + 26, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 13) {
          probe.phase = 14
          kv("save.sprayAfter", surface.saveTo(Quickshell.env("PAINT_TEST_SPRAY_AFTER")))
          kv("surface.canUndo.afterSpray", surface.canUndo)
          kv("surface.undoDepth.afterSpray", surface.undoDepth)
          // Blank the sheet, then exercise the no-artwork appearance path.
          surface.paper = "#101012"
          surface.resetDocument()
          stepTimer.start()
          return
        }
        if (probe.phase === 14) {
          probe.phase = 15
          surface.paper = "#f9fafb"
          stepTimer.start()
          return
        }
        if (probe.phase === 15) {
          probe.phase = 16
          probe.pickerAt(32, 24)
          stepTimer.start()
          return
        }
        if (probe.phase === 16) {
          probe.phase = 17
          kv("blank.paper", probe.picked)
          // A released rectangle must keep the dragged size, not collapse to
          // a click-sized shape. Its stroke is blue; a later fill is green.
          surface.tool = "rect"
          surface.ink = "#0000ff"
          surface.brushSize = 4
          surface.resetDocument()
          surface.zoomReset()
          const rx = surface.offsetX
          const ry = surface.offsetY
          surface.beginAt(rx + 8, ry + 8, false)
          surface.moveTo(rx + 40, ry + 28, false)
          surface.endAt(rx + 40, ry + 28, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 17) {
          probe.phase = 18
          probe.pickerAt(24, 8)
          stepTimer.start()
          return
        }
        if (probe.phase === 18) {
          probe.phase = 19
          kv("shape.topEdge", probe.picked)
          probe.pickerAt(40, 18)
          stepTimer.start()
          return
        }
        if (probe.phase === 19) {
          probe.phase = 20
          kv("shape.rightEdge", probe.picked)
          surface.tool = "fill"
          surface.ink = "#00ff00"
          surface.beginAt(surface.offsetX + 20, surface.offsetY + 18, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 20) {
          probe.phase = 21
          probe.pickerAt(10, 18)
          stepTimer.start()
          return
        }
        if (probe.phase === 21) {
          probe.phase = 22
          kv("shape.innerFill", probe.picked)
          // Round-trip the transparent artwork through the same PNG data URL
          // a project stores, then read a painted pixel back.
          probe.projectImage = surface.dataUrl()
          surface.loadProject(64, 48, probe.projectImage)
          stepTimer.start()
          return
        }
        if (probe.phase === 22) {
          probe.phase = 23
          probe.pickerAt(20, 18)
          stepTimer.start()
          return
        }
        if (probe.phase === 23) {
          probe.phase = 24
          kv("project.restored", probe.picked)
          // Leave the view away from fit, then animate back. The 420ms wait
          // covers both the slow fit glide and the reduced-motion fallback.
          surface.zoom = 0.5
          surface.offsetX = 0
          surface.offsetY = 0
          surface.zoomFitAnimated()
          stepTimer.interval = 420
          stepTimer.start()
          return
        }
        if (probe.phase === 24) {
          probe.phase = 25
          kv("zoom.fit", surface.zoom)
          surface._zoomAt(surface.width / 2, surface.height / 2, 2)
          stepTimer.start()
          return
        }
        if (probe.phase === 25) {
          probe.phase = 26
          kv("zoom.wheel", surface.zoom)
          // Rectangle, ellipse and line must preview with the exact pixels
          // that release will commit.
          probe.startShape("rect", 8, 8, 40, 28)
          stepTimer.start()
          return
        }
        if (probe.phase === 26) {
          probe.phase = 27
          probe.captureShape()
          stepTimer.start()
          return
        }
        if (probe.phase === 27) {
          probe.phase = 28
          probe.compareShape()
          probe.startShape("ellipse", 10, 9, 46, 31)
          stepTimer.start()
          return
        }
        if (probe.phase === 28) {
          probe.phase = 29
          probe.captureShape()
          stepTimer.start()
          return
        }
        if (probe.phase === 29) {
          probe.phase = 30
          probe.compareShape()
          probe.startShape("line", 7, 34, 50, 10)
          stepTimer.start()
          return
        }
        if (probe.phase === 30) {
          probe.phase = 31
          probe.captureShape()
          stepTimer.start()
          return
        }
        if (probe.phase === 31) {
          probe.phase = 32
          probe.compareShape()
          // The spray overlay must already exist before the first dab.
          surface.resetDocument()
          const spray = probe.findItem(surface, "paintSprayPreview")
          kv("spray.previewExists", spray !== null)
          kv("spray.previewVisible.idle", spray !== null ? spray.visible : false)
          kv("spray.previewIdle", spray !== null && spray.opacity < 0.001)
          kv("spray.previewIdleWidth", spray !== null ? spray.width : -1)
          surface.tool = "spray"
          surface.ink = "#0000ff"
          surface.brushSize = 16
          surface.zoomReset()
          surface.beginAt(surface.offsetX + 20, surface.offsetY + 20, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 32) {
          probe.phase = 33
          // Freeze the held spray, then give its final paint a frame to land.
          // Otherwise getImageData can race the overlay and report a missing
          // dab that the release then commits.
          surface.sprayClock.stop()
          const spray = probe.findItem(surface, "paintSprayPreview")
          if (spray !== null) spray.requestPaint()
          const rect = surface.sprayRect
          kv("spray.previewActive", spray !== null && spray.opacity > 0.99)
          kv("spray.previewWidth", spray !== null ? spray.width : -1)
          kv("spray.previewRect", spray !== null ? JSON.stringify(rect) : "null")
          stepTimer.interval = 120
          stepTimer.start()
          return
        }
        if (probe.phase === 33) {
          probe.phase = 34
          const spray = probe.findItem(surface, "paintSprayPreview")
          const rect = surface.sprayRect
          probe.sprayRectSaved = { x: rect.x, y: rect.y, w: rect.w, h: rect.h }
          const pixels = spray.getContext("2d")
            .getImageData(0, 0, spray.width, spray.height).data
          probe.sprayPixels = new Array(pixels.length)
          for (let i = 0; i < pixels.length; i++) probe.sprayPixels[i] = pixels[i]
          surface.endAt(surface.offsetX + 20, surface.offsetY + 20, false)
          stepTimer.interval = 180
          stepTimer.start()
          return
        }
        if (probe.phase === 34) {
          probe.phase = 35
          const spray = probe.findItem(surface, "paintSprayPreview")
          const art = probe.findItem(surface, "paintArtCanvas")
          const rect = probe.sprayRectSaved
          const pixels = art.getContext("2d")
            .getImageData(rect.x, rect.y, rect.w, rect.h).data
          const committed = new Array(pixels.length)
          for (let i = 0; i < pixels.length; i++) committed[i] = pixels[i]
          probe.sprayDiff = probe.pixelDiff(probe.sprayPixels, committed)
          kv("spray.pixelDiff", probe.sprayDiff)
          let detail = []
          for (let i = 0; i < committed.length && detail.length < 12; i++) {
            if (probe.sprayPixels[i] !== committed[i])
              detail.push(i + ":" + probe.sprayPixels[i] + "/" + committed[i])
          }
          kv("spray.pixelDiffDetail", detail.join(","))
          kv("spray.previewIdleAfter", spray !== null && spray.opacity < 0.001)
          kv("spray.undoDepth", surface.undoDepth)
          // A bucket on a blank sheet is the whole-canvas fast path.
          surface.tool = "fill"
          surface.ink = "#00ff00"
          surface.resetDocument()
          surface.zoomReset()
          kv("fill.blankBefore", surface._blank)
          surface.beginAt(surface.offsetX + 20, surface.offsetY + 20, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 35) {
          probe.phase = 36
          kv("fill.blankAfter", surface._blank)
          kv("fill.blankUndoDepth", surface.undoDepth)
          probe.pickerAt(32, 24)
          stepTimer.start()
          return
        }
        if (probe.phase === 36) {
          probe.phase = 37
          kv("fill.blankColor", probe.picked)
          surface.undo()
          probe.pickerAt(32, 24)
          stepTimer.start()
          return
        }
        if (probe.phase === 37) {
          probe.phase = 38
          kv("fill.blankUndoColor", probe.picked)
          // Panning changes the camera, so it must also opt out of auto-fit;
          // a later window resize must not snap the panned view back.
          surface.resetDocument()
          surface.zoomFit()
          kv("pan.autoFitBefore", surface.autoFit)
          const beforeX = surface.offsetX
          surface.beginPan(100, 100)
          const moved = surface.panTo(130, 120)
          kv("pan.moved", moved && Math.abs(surface.offsetX - beforeX - 30) < 0.001)
          kv("pan.autoFitAfter", surface.autoFit)
          surface.endPan()
          stepTimer.start()
          return
        }
        if (probe.phase === 38) {
          probe.phase = 39
          // Release a stroke, then undo in the same turn: the undo must flush
          // the queued stroke first, not target the previous operation.
          surface.resetDocument()
          surface.zoomReset()
          surface.tool = "brush"
          surface.ink = "#ff0000"
          surface.brushSize = 10
          surface.beginAt(surface.offsetX + 20, surface.offsetY + 20, false)
          surface.moveTo(surface.offsetX + 20, surface.offsetY + 40, false)
          surface.endAt(surface.offsetX + 20, surface.offsetY + 40, false)
          kv("undo.immediateCall", surface.undo())
          stepTimer.start()
          return
        }
        if (probe.phase === 39) {
          probe.phase = 40
          kv("undo.immediateDepth", surface.undoDepth)
          kv("undo.immediateRedo", surface.canRedo)
          probe.pickerAt(20, 30)
          stepTimer.start()
          return
        }
        if (probe.phase === 40) {
          probe.phase = 41
          kv("undo.immediateColor", probe.picked)
          // Release a stroke and immediately fill a blank area before the
          // stroke's paint lands. The fill must not take the blank-sheet fast
          // path and erase the pending stroke.
          surface.resetDocument()
          surface.zoomReset()
          surface.tool = "brush"
          surface.ink = "#ff0000"
          surface.brushSize = 12
          surface.beginAt(surface.offsetX + 12, surface.offsetY + 12, false)
          surface.moveTo(surface.offsetX + 30, surface.offsetY + 12, false)
          surface.endAt(surface.offsetX + 30, surface.offsetY + 12, false)
          surface.tool = "fill"
          surface.ink = "#00ff00"
          surface.beginAt(surface.offsetX + 50, surface.offsetY + 40, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 41) {
          probe.phase = 42
          probe.pickerAt(20, 12)
          stepTimer.start()
          return
        }
        if (probe.phase === 42) {
          probe.phase = 43
          kv("fill.raceStroke", probe.picked)
          probe.pickerAt(50, 40)
          stepTimer.start()
          return
        }
        if (probe.phase === 43) {
          probe.phase = 44
          kv("fill.raceArea", probe.picked)
          // A bucket that changes nothing must not mark the document dirty.
          probe.changedCount = 0
          surface.tool = "fill"
          surface.ink = "#00ff00"
          kv("fill.noopDepthBefore", surface.undoDepth)
          surface.beginAt(surface.offsetX + 50, surface.offsetY + 40, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 44) {
          probe.phase = 45
          kv("fill.noopChanged", probe.changedCount)
          kv("fill.noopDepthAfter", surface.undoDepth)
          // Re-open the same project image twice. The second open may reuse an
          // already-decoded Canvas image and must still adopt its pixels.
          surface.loadProject(64, 48, probe.projectImage)
          stepTimer.start()
          return
        }
        if (probe.phase === 45) {
          probe.phase = 46
          surface.loadProject(64, 48, probe.projectImage)
          stepTimer.start()
          return
        }
        if (probe.phase === 46) {
          probe.phase = 47
          probe.pickerAt(20, 18)
          stepTimer.start()
          return
        }
        if (probe.phase === 47) {
          probe.phase = 48
          kv("project.reloadColor", probe.picked)
          // The dirty flag follows the saved history position, not just the
          // fact that the document changed once.
          paintWin.newDocument(64, 48)
          const ws = probe.findItem(paintWin.window.contentItem, "paintSurface")
          ws.zoomReset()
          ws.tool = "brush"
          ws.ink = "#ff0000"
          ws.brushSize = 6
          ws.beginAt(ws.offsetX + 10, ws.offsetY + 10, false)
          ws.moveTo(ws.offsetX + 30, ws.offsetY + 10, false)
          ws.endAt(ws.offsetX + 30, ws.offsetY + 10, false)
          kv("dirty.beforeSave", paintWin.dirty)
          kv("dirty.save", paintWin.saveTo(Quickshell.env("PAINT_TEST_DIRTY_PNG")))
          kv("dirty.afterSave", paintWin.dirty)
          stepTimer.start()
          return
        }
        if (probe.phase === 48) {
          probe.phase = 49
          paintWin.undo()
          stepTimer.start()
          return
        }
        if (probe.phase === 49) {
          probe.phase = 50
          kv("dirty.afterUndo", paintWin.dirty)
          paintWin.redo()
          stepTimer.start()
          return
        }
        if (probe.phase === 50) {
          kv("dirty.afterRedo", paintWin.dirty)
          // The width lane mirrors the two palette rows: a tile-high readout
          // on top, then a track-only slider on the bottom row.
          const root = paintWin.window.contentItem
          const slider = probe.findItem(root, "paintBrushSlider")
          const readout = probe.findItem(root, "paintBrushReadout")
          const track = probe.findItem(slider, "sliderTrack")
          const tile = probe.findItem(root, "paintBlackInk")
          const palette = probe.findItem(root, "paintPalette")
          const bottom = probe.findItem(root, "paintBottomBar")
          kv("slider.found", slider !== null)
          kv("slider.compact", slider !== null ? slider.compact : false)
          kv("slider.trackOnly", slider !== null ? slider.trackOnly : false)
          kv("slider.height", slider !== null ? slider.height : -1)
          kv("slider.tileHeight", tile !== null ? tile.height : -1)
          kv("slider.width", slider !== null ? slider.width : -1)
          kv("slider.paletteWidth", palette !== null ? palette.width : -1)
          kv("slider.topDelta", slider !== null && palette !== null
            ? Math.round(slider.mapToItem(root, 0, 0).y
              - palette.mapToItem(root, 0, 0).y) : -1)
          kv("slider.bottomDelta", slider !== null && palette !== null
            ? Math.round((slider.mapToItem(root, 0, 0).y + slider.height)
              - (palette.mapToItem(root, 0, 0).y + palette.height)) : -1)
          kv("slider.readoutTop", readout !== null ? readout.y : -1)
          kv("slider.readoutLeft", readout !== null ? readout.x : -1)
          kv("slider.readoutHeight", readout !== null ? readout.height : -1)
          kv("slider.readoutTopDelta", readout !== null && palette !== null
            ? Math.round(readout.mapToItem(root, 0, 0).y
              - palette.mapToItem(root, 0, 0).y) : -1)
          kv("slider.readoutSize", readout !== null ? readout.font.pixelSize : -1)
          kv("slider.trackTop", track !== null ? track.y : -1)
          kv("slider.trackHeight", track !== null ? track.height : -1)
          kv("slider.trackRadius", track !== null ? track.radius : -1)
          kv("slider.tileRadius", tile !== null ? tile.radius : -1)
          kv("bar.spawnFlush", bottom !== null
            ? bottom.y + bottom.height - bottom.parent.height : -1)
          kv("bar.chromeReadyAtBuild", paintWin.chromeReady)
          // A queued bucket click is still a document change; closing must
          // flush it before consulting the dirty flag.
          paintWin.newDocument(64, 48)
          const closeSurface = probe.findItem(root, "paintSurface")
          closeSurface.zoomReset()
          closeSurface.tool = "fill"
          closeSurface.ink = "#00ff00"
          closeSurface.beginAt(closeSurface.offsetX + 10, closeSurface.offsetY + 10, false)
          kv("close.queuedFillDirty", paintWin.dirty)
          kv("close.queuedFillRequest", paintWin.requestClose())
          kv("close.queuedFillDirtyAfter", paintWin.dirty)
          kv("close.queuedFillPrompt", paintWin.closePromptOpen)
          paintWin.cancelPrompt()
          // A clear is undoable without storing a second full-document
          // snapshot; redo replays the known transparent result.
          surface.resetDocument()
          surface.zoomReset()
          surface.tool = "brush"
          surface.ink = "#ff0000"
          surface.brushSize = 4
          surface.beginAt(surface.offsetX + 10, surface.offsetY + 10, false)
          surface.moveTo(surface.offsetX + 30, surface.offsetY + 30, false)
          surface.endAt(surface.offsetX + 30, surface.offsetY + 30, false)
          surface.clearCanvas()
          probe.phase = 51
          stepTimer.start()
          return
        }
        if (probe.phase === 51) {
          probe.phase = 52
          surface.undo()
          stepTimer.start()
          return
        }
        if (probe.phase === 52) {
          probe.phase = 53
          probe.pickerAt(12, 12)
          stepTimer.start()
          return
        }
        if (probe.phase === 53) {
          probe.phase = 54
          kv("clear.undoColor", probe.picked)
          surface.redo()
          stepTimer.start()
          return
        }
        if (probe.phase === 54) {
          probe.phase = 55
          probe.pickerAt(12, 12)
          stepTimer.start()
          return
        }
        if (probe.phase === 55) {
          kv("clear.redoColor", probe.picked)
          // A shortcut can end a shape drag before the pointer release. The
          // committed shape must still use the last preview endpoint.
          surface.resetDocument()
          surface.zoomReset()
          surface.tool = "rect"
          surface.ink = "#0000ff"
          surface.brushSize = 2
          surface.beginAt(surface.offsetX + 10, surface.offsetY + 10, false)
          surface.moveTo(surface.offsetX + 40, surface.offsetY + 30, false)
          kv("shape.finishRequested", surface.finishGesture())
          probe.phase = 56
          stepTimer.start()
          return
        }
        if (probe.phase === 56) {
          probe.phase = 57
          probe.pickerAt(25, 10)
          stepTimer.start()
          return
        }
        if (probe.phase === 57) {
          kv("shape.finishTop", probe.picked)
          // Undoing the only stroke must restore the fast bucket path too; a
          // blank raster that lost its flag would take the slow flood route.
          surface.resetDocument()
          surface.zoomReset()
          surface.tool = "brush"
          surface.ink = "#ff0000"
          surface.brushSize = 4
          surface.beginAt(surface.offsetX + 10, surface.offsetY + 10, false)
          surface.moveTo(surface.offsetX + 30, surface.offsetY + 30, false)
          surface.endAt(surface.offsetX + 30, surface.offsetY + 30, false)
          probe.phase = 58
          stepTimer.start()
          return
        }
        if (probe.phase === 58) {
          probe.phase = 59
          surface.undo()
          stepTimer.start()
          return
        }
        if (probe.phase === 59) {
          probe.phase = 60
          surface.flushArt()
          kv("fill.undoToBlank", surface._blank)
          surface.tool = "fill"
          surface.ink = "#00ff00"
          surface.beginAt(surface.offsetX + 20, surface.offsetY + 20, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 60) {
          probe.phase = 61
          surface.flushArt()
          kv("fill.undoToBlankUniform", surface._uniformColor)
          probe.pickerAt(32, 24)
          stepTimer.start()
          return
        }
        if (probe.phase === 61) {
          probe.phase = 62
          kv("fill.undoToBlankColor", probe.picked)
          surface.tool = "fill"
          surface.ink = "#0000ff"
          surface.beginAt(surface.offsetX + 20, surface.offsetY + 20, false)
          stepTimer.start()
          return
        }
        if (probe.phase === 62) {
          probe.phase = 63
          kv("fill.uniformRefill", surface._uniformColor)
          probe.pickerAt(32, 24)
          stepTimer.start()
          return
        }
        if (probe.phase === 63) {
          probe.phase = 64
          kv("fill.uniformRefillColor", probe.picked)
          surface.undo()
          stepTimer.start()
          return
        }
        if (probe.phase === 64) {
          probe.phase = 65
          surface.flushArt()
          kv("fill.uniformUndoState", surface._uniformColor)
          probe.pickerAt(32, 24)
          stepTimer.start()
          return
        }
        if (probe.phase === 65) {
          probe.phase = 66
          kv("fill.uniformUndoColor", probe.picked)
          surface.redo()
          stepTimer.start()
          return
        }
        if (probe.phase === 66) {
          probe.phase = 67
          surface.flushArt()
          kv("fill.uniformRedoState", surface._uniformColor)
          probe.pickerAt(32, 24)
          stepTimer.start()
          return
        }
        if (probe.phase === 67) {
          kv("fill.uniformRedoColor", probe.picked)
          // Pen/pencil follows the width slider and commits that same width.
          surface.resetDocument()
          surface.zoomReset()
          surface.tool = "pencil"
          surface.ink = "#ff0000"
          surface.brushSize = 12
          kv("pencil.sliderWidth", surface._strokeWidth())
          surface.beginAt(surface.offsetX + 10, surface.offsetY + 20, false)
          surface.moveTo(surface.offsetX + 40, surface.offsetY + 20, false)
          surface.endAt(surface.offsetX + 40, surface.offsetY + 20, false)
          kv("pencil.opWidth", surface._queue.length > 0
            ? surface._queue[0].width : -1)
          surface.flushArt()
          probe.pickerAt(25, 25)
          probe.phase = 68
          stepTimer.start()
          return
        }
        if (probe.phase === 68) {
          probe.phase = 69
          kv("pencil.insideWidth", probe.picked)
          probe.pickerAt(25, 30)
          stepTimer.start()
          return
        }
        if (probe.phase === 69) {
          kv("pencil.outsideWidth", probe.picked)
          kv("probe.error", probe.failure === "" ? "none" : probe.failure)
          console.log("##DONE##")
        }
      } catch (error) {
        probe.fail("phase" + probe.phase, error)
        kv("probe.error", probe.failure)
        console.log("##DONE##")
      }
    }
  }
}
