pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "../../annotations/AnnotationTools.js" as AnnotationTools

// The crop frame over the picture. Its host mirrors the image transform, so
// its coordinates are document pixels and rotation, zoom and pan need no
// second mapping. It sits above the ink as well as the picture: the dim mask
// has to cover markup outside the frame too. The reverse scale keeps the
// border, handles and hit targets the same size on screen at every zoom level.
//
// The frame is owned by the window; this item only edits a draft and reports
// it. Pressing inside moves the frame, pressing a handle resizes it, and
// pressing outside starts a new selection. Apply closes the frame: the
// viewport becomes the cropped document, so no border is left around it.
Item {
  id: root

  property var frame: null
  property bool cropActive: false
  property real viewScale: 1

  readonly property var rect: root.frame !== null
    ? root.frame : ({ x: 0, y: 0, w: 0, h: 0 })
  readonly property real invScale: root.viewScale > 0 ? 1 / root.viewScale : 1
  readonly property real handlePx: 10
  readonly property real handle: root.handlePx * root.invScale
  // The visible square stays small, but the catch target is deliberately much
  // larger: a 56px screen-space halo around each corner and edge midpoint is
  // easy to acquire without turning the crop frame into a block of dots.
  readonly property real grabPx: 56
  readonly property real grab: root.grabPx * root.invScale
  readonly property real edge: 1.5 * root.invScale
  // The eight handle positions and their cursors come from the shared table
  // the region selector uses. One order for every resizable frame means a
  // handle cannot mean different corners on different surfaces.
  readonly property var spots: AnnotationTools.resizeSpots()

  signal frameEdited(var frame)

  visible: root.frame !== null
  // Handles sit centred on the frame edge, so half of each square lives
  // outside the picture. The image viewport clips its decoders, not this
  // overlay, which lets the full catch point paint over the border.
  clip: false

  property real _startX: 0
  property real _startY: 0
  property var _startFrame: null
  property bool _moving: false
  property bool _drawing: false
  property int _handleIndex: -1

  function _clamp(v, lo, hi) {
    return Math.max(lo, Math.min(hi, v))
  }

  function _norm(x0, y0, x1, y1) {
    const w = root.width
    const h = root.height
    const ax = root._clamp(Math.min(x0, x1), 0, w)
    const ay = root._clamp(Math.min(y0, y1), 0, h)
    const bx = root._clamp(Math.max(x0, x1), 0, w)
    const by = root._clamp(Math.max(y0, y1), 0, h)
    // The 1px floor must move the origin back inside the document when the
    // drag lands on the far edge; otherwise the frame paints one pixel past
    // it and Apply has to clamp a rect the user never saw.
    const x = Math.min(ax, Math.max(0, w - 1))
    const y = Math.min(ay, Math.max(0, h - 1))
    return { x: x, y: y, w: Math.max(1, bx - x), h: Math.max(1, by - y) }
  }

  function _handleAt(px, py) {
    const r = root.rect
    const reach = root.grab / 2
    for (let i = 0; i < root.spots.length; i++) {
      const hx = r.x + root.spots[i].fx * r.w
      const hy = r.y + root.spots[i].fy * r.h
      if (Math.abs(px - hx) <= reach && Math.abs(py - hy) <= reach) return i
    }
    return -1
  }

  function _inside(px, py) {
    const r = root.rect
    return px >= r.x && px <= r.x + r.w && py >= r.y && py <= r.y + r.h
  }

  function _handleRect(index) {
    const r = root.rect
    const s = root.handle
    const spot = root.spots[index]
    return { x: r.x + spot.fx * r.w - s / 2, y: r.y + spot.fy * r.h - s / 2 }
  }

  function _begin(mouse) {
    root._startX = mouse.x
    root._startY = mouse.y
    root._startFrame = root.frame !== null
      ? { x: root.rect.x, y: root.rect.y, w: root.rect.w, h: root.rect.h }
      : null
    root._moving = false
    root._drawing = false
    root._handleIndex = root._handleAt(mouse.x, mouse.y)
    if (root._handleIndex >= 0) return
    if (root._inside(mouse.x, mouse.y)) {
      root._moving = true
      return
    }
    root._drawing = true
    root.frameEdited(root._norm(mouse.x, mouse.y, mouse.x + 1, mouse.y + 1))
  }

  function _beginHandle(index, px, py) {
    root._startX = px
    root._startY = py
    root._startFrame = root.frame !== null
      ? { x: root.rect.x, y: root.rect.y, w: root.rect.w, h: root.rect.h }
      : null
    root._handleIndex = index
    root._moving = false
    root._drawing = false
  }

  function _moveAt(px, py) {
    if (root._handleIndex >= 0 && root._startFrame !== null) {
      const s = root._startFrame
      let x0 = s.x
      let y0 = s.y
      let x1 = s.x + s.w
      let y1 = s.y + s.h
      const h = root._handleIndex
      if (h === 0 || h === 6 || h === 7) x0 = px
      if (h === 2 || h === 3 || h === 4) x1 = px
      if (h === 0 || h === 1 || h === 2) y0 = py
      if (h === 4 || h === 5 || h === 6) y1 = py
      root.frameEdited(root._norm(x0, y0, x1, y1))
      return
    }
    if (root._moving && root._startFrame !== null) {
      const s = root._startFrame
      const x = root._clamp(s.x + px - root._startX, 0, root.width - s.w)
      const y = root._clamp(s.y + py - root._startY, 0, root.height - s.h)
      root.frameEdited({ x: x, y: y, w: s.w, h: s.h })
      return
    }
    if (root._drawing) {
      root.frameEdited(root._norm(root._startX, root._startY, px, py))
    }
  }

  function _move(mouse) {
    root._moveAt(mouse.x, mouse.y)
  }

  function _end() {
    root._moving = false
    root._drawing = false
    root._handleIndex = -1
    root._startFrame = null
  }

  // Four plates rather than one clip path: the outside is dimmed and the
  // selected pixels keep their color. The frame itself is left transparent so
  // annotations and the grade remain visible through the selection.
  Rectangle {
    x: 0
    y: 0
    width: root.width
    height: Math.max(0, root.rect.y)
    color: Ui.tint("background_0", 0.66)
  }
  Rectangle {
    x: 0
    y: root.rect.y + root.rect.h
    width: root.width
    height: Math.max(0, root.height - y)
    color: Ui.tint("background_0", 0.66)
  }
  Rectangle {
    x: 0
    y: root.rect.y
    width: Math.max(0, root.rect.x)
    height: root.rect.h
    color: Ui.tint("background_0", 0.66)
  }
  Rectangle {
    x: root.rect.x + root.rect.w
    y: root.rect.y
    width: Math.max(0, root.width - x)
    height: root.rect.h
    color: Ui.tint("background_0", 0.66)
  }

  Rectangle {
    x: root.rect.x
    y: root.rect.y
    width: root.rect.w
    height: root.rect.h
    color: "transparent"
    border.width: root.edge
    border.color: Ui.solid("accent")
  }

  // A fine mesh, drawn only while the frame is editable. Sixteen divisions
  // give close alignment guides while the frame is being placed; the mesh
  // belongs to the image, not to the frame, so it stays put while the crop
  // rectangle moves or resizes and reads as a guide, not as part of the
  // selection.
  Repeater {
    model: 15

    delegate: Rectangle {
      required property int index

      visible: root.cropActive
      x: root.width * (index + 1) / 16
      y: 0
      width: root.edge
      height: root.height
      color: Ui.tint("foreground_0", 0.22)
    }
  }
  Repeater {
    model: 15

    delegate: Rectangle {
      required property int index

      visible: root.cropActive
      x: 0
      y: root.height * (index + 1) / 16
      width: root.width
      height: root.edge
      color: Ui.tint("foreground_0", 0.22)
    }
  }


  MouseArea {
    anchors.fill: parent
    enabled: root.cropActive
    acceptedButtons: Qt.LeftButton
    onPositionChanged: function(mouse) {
      if (mouse.buttons & Qt.LeftButton) root._move(mouse)
    }
    onPressed: function(mouse) { root._begin(mouse) }
    onReleased: root._end()
    onCanceled: root._end()
  }

  // Each catch point is one visible block the size of the hit target, with a
  // small painted square centred inside it. The pointer surface is part of
  // that block rather than a separate transparent overlay: the same shape the
  // region selector uses. The full 56px block starts the handle's drag, so the
  // 10px paint is only the visual centre.
  Repeater {
    model: 8

    delegate: Item {
      id: grabArea

      required property int index
      readonly property int handleIndex: index
      readonly property var place: root._handleRect(handleIndex)

      x: place.x + root.handle / 2 - root.grab / 2
      y: place.y + root.handle / 2 - root.grab / 2
      width: root.grab
      height: root.grab
      visible: root.cropActive
      z: 1

      Rectangle {
        anchors.centerIn: parent
        width: root.handle
        height: root.handle
        radius: 0
        color: Ui.solid("background_0")
        border.width: root.edge
        border.color: Ui.solid("accent")
      }

      MouseArea {
        anchors.fill: parent
        enabled: root.cropActive
        acceptedButtons: Qt.LeftButton
        preventStealing: true
        cursorShape: root.spots[grabArea.handleIndex] !== undefined
          ? root.spots[grabArea.handleIndex].cur : Qt.ArrowCursor
        onPressed: function(mouse) {
          const p = grabArea.mapToItem(root, mouse.x, mouse.y)
          root._beginHandle(grabArea.handleIndex, p.x, p.y)
        }
        onPositionChanged: function(mouse) {
          if (!(mouse.buttons & Qt.LeftButton)) return
          const p = grabArea.mapToItem(root, mouse.x, mouse.y)
          root._moveAt(p.x, p.y)
        }
        onReleased: root._end()
        onCanceled: root._end()
      }
    }
  }
}
