pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "CanvasModel.js" as Model
import "../../../common/image/CanvasTheme.js" as Theme

// Page minimap. Shapes are simplified to their axis-aligned bounds, which is
// what a navigation view needs. The map scales with the live canvas zoom;
// the viewport rectangle is the live camera.
Item {
  id: root

  property var host: null
  property int revision: 0
  property string pageId: ""
  property real camX: 0
  property real camY: 0
  property real zoom: 1
  property real viewW: 1
  property real viewH: 1
  property bool dark: false

  width: 196
  height: 132

  Rectangle {
    anchors.fill: parent
    radius: RoundingPolicy.radius
    color: Ui.solid("background_0")
    border.width: 1
    // Opaque blend: a translucent border would show the page through the
    // minimap's edge instead of drawing the edge itself. The light palette
    // needs a stronger mix; 20% of a dark ink on a near-white page was almost
    // invisible at one pixel.
    border.color: Ui.mix("background_0", "foreground_1", root.dark ? 0.2 : 0.35)
  }

  Canvas {
    id: map

    anchors.fill: parent
    anchors.margins: 1
    renderStrategy: Canvas.Immediate

    onPaint: {
      const ctx = getContext("2d")
      if (ctx === null || root.host === null) return
      const palette = Theme.palette(root.dark)
      const w = width, h = height
      ctx.setTransform(1, 0, 0, 1, 0, 0)
      ctx.clearRect(0, 0, w, h)
      ctx.fillStyle = palette.background
      ctx.fillRect(0, 0, w, h)
      const proj = root.projection(w, h)
      const tops = Model.topLevelShapes(root.host.doc, root.pageId)
      for (let i = 0; i < tops.length; i++) {
        const s = tops[i]
        const b = Model.shapeBounds(root.host.doc, s)
        if (b === null) continue
        ctx.fillStyle = s.type === "frame" ? Ui.tint("accent", 0.08) : Ui.tint("foreground_1", 0.28)
        ctx.strokeStyle = s.type === "frame" ? Ui.tint("accent", 0.5) : Ui.tint("foreground_1", 0.45)
        ctx.lineWidth = 1
        const x = proj.x + b.x * proj.scale
        const y = proj.y + b.y * proj.scale
        const sw = Math.max(1, b.w * proj.scale)
        const sh = Math.max(1, b.h * proj.scale)
        ctx.fillRect(x, y, sw, sh)
        ctx.strokeRect(x + 0.5, y + 0.5, Math.max(0, sw - 1), Math.max(0, sh - 1))
      }
      const viewX = root.camX - root.viewW / (2 * Math.max(0.001, root.zoom))
      const viewY = root.camY - root.viewH / (2 * Math.max(0.001, root.zoom))
      const viewW = root.viewW / Math.max(0.001, root.zoom)
      const viewH = root.viewH / Math.max(0.001, root.zoom)
      ctx.strokeStyle = Ui.solid("accent")
      ctx.lineWidth = 1.5
      ctx.strokeRect(proj.x + viewX * proj.scale, proj.y + viewY * proj.scale,
        Math.max(2, viewW * proj.scale), Math.max(2, viewH * proj.scale))
    }

    Connections {
      target: root
      function onRevisionChanged() { map.requestPaint() }
      function onPageIdChanged() { map.requestPaint() }
      function onCamXChanged() { map.requestPaint() }
      function onCamYChanged() { map.requestPaint() }
      function onZoomChanged() { map.requestPaint() }
      function onViewWChanged() { map.requestPaint() }
      function onViewHChanged() { map.requestPaint() }
      function onDarkChanged() { map.requestPaint() }
    }

    Component.onCompleted: requestPaint()
  }

  // One mapping for paint and pointer: both must see the same live zoom and
  // camera, or clicking a spot would navigate somewhere the map did not show.
  function projection(w, h) {
    if (root.host === null) return { scale: 1, x: 0, y: 0 }
    return Model.minimapProjection(root.host.doc, root.pageId, w, h, 10,
      root.zoom, root.camX, root.camY)
  }

  // Screen delta to camera delta. Kept in one place so the pointer handler
  // already knows the camera it is moving before it asks the map to redraw.
  function cameraAfterDrag(start, x, y, scale) {
    if (start === null || !(scale > 0)) return null
    return {
      x: start.camX + (x - start.x) / scale,
      y: start.camY + (y - start.y) / scale
    }
  }

  MouseArea {
    objectName: "canvasMinimapInput"

    // Match the painted canvas, not the one-pixel border around it, so the
    // pointer mapping and the projection share the same origin and size.
    anchors.fill: map
    cursorShape: Qt.CrossCursor
    // The minimap is a surface over the page; a right-click or wheel here is
    // still a minimap interaction, not a canvas context menu or zoom.
    acceptedButtons: Qt.AllButtons
    onWheel: wheel => wheel.accepted = true
    // At more than 100% the map is camera-centred, so reprojecting the cursor
    // after each move feeds the camera move back into the mapping and makes
    // the drag run away. Carry the press origin and apply the screen delta to
    // that camera instead.
    property var dragStart: null

    function worldAt(x, y) {
      if (root.host === null) return null
      const proj = root.projection(map.width, map.height)
      return { x: (x - proj.x) / proj.scale, y: (y - proj.y) / proj.scale }
    }

    onPressed: mouse => {
      const p = worldAt(mouse.x, mouse.y)
      if (p === null) {
        dragStart = null
        return
      }
      dragStart = { x: mouse.x, y: mouse.y, camX: p.x, camY: p.y }
      root.host.setCamera(p.x, p.y, root.zoom)
    }

    onPositionChanged: mouse => {
      if (!pressed || dragStart === null) return
      if (root.host === null) {
        dragStart = null
        return
      }
      const proj = root.projection(map.width, map.height)
      const next = root.cameraAfterDrag(dragStart, mouse.x, mouse.y, proj.scale)
      if (next !== null) root.host.setCamera(next.x, next.y, root.zoom)
    }

    onReleased: dragStart = null
  }
}
