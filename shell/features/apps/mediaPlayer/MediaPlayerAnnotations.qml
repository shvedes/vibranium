pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Shapes
import qs.common
import "../../../common/image/AnnotationPaint.js" as Paint
import "AnnotationBlur.js" as Blur

// The ink backing and the history use document pixels. The viewer's live
// transform places the backing over the picture and maps pointer input to
// the same document without repainting ink on each zoom frame.
Item {
  id: root

  // Document (image pixel) extent.
  property real docWidth: 0
  property real docHeight: 0
  // Display-space center of the image and its scale.
  property real centerX: 0
  property real centerY: 0
  property real viewScale: 1
  property real imageRotation: 0
  // Where the visible document's origin sits in the source image. The viewer
  // crops by showing a window into the source and shifting strokes into that
  // window, so the blur plate (which is still the full source) needs the same
  // offset when a region samples it.
  property real docOffsetX: 0
  property real docOffsetY: 0

  // Empty means "no tool": the surface is invisible and inert, and the
  // viewer's pan area owns the pointer.
  property string tool: ""
  property string ink: "#ff5555"
  property real penWidth: 3
  property int fontSize: 28
  property bool interactive: true
  // The blurred copy of the picture, at plate resolution, and the scale factor
  // from document pixels into that plate. The blur layer crops this one texture
  // per region, so a region costs a clip and a stretch, not a live blur shader.
  property url photoSource
  property real photoWidth: root.docWidth
  property real photoHeight: root.docHeight
  property string blurPlateSource: ""
  property real blurPlateK: 1
  // True while the ordered compositor has painted a frame that replaces the
  // ordinary photo + ink layers. Kept separate from the canvas's own visible
  // flag: a Canvas that is invisible does not paint, so the surface has to be
  // visible (and transparent until ready) for the first frame to exist at all.
  property bool composited: false

  // History is the committed document. The eraser carries its own draft
  // until release, so cancelling a drag simply drops that projection.
  property var _history: ({ frames: [[]], index: 0 })
  property var _eraseDraft: null
  property var _preview: null
  readonly property var _committed: root._history.frames[root._history.index]
  readonly property var strokes: root._eraseDraft ?? root._committed
  readonly property var preview: root._preview

  // Draft text lives in document pixels and keeps a display-space field.
  property var textStart: null
  property var textEnd: null
  readonly property var textRect: root.textStart !== null && root.textEnd !== null
    ? Paint.normRect(root.textStart.x, root.textStart.y, root.textEnd.x, root.textEnd.y)
    : null
  property var textBox: null
  property real textBoxFont: 0

  // Wheel input while an ink tool owns the pointer. The viewer owns the zoom
  // state, so the surface reports the step instead of scaling itself. The
  // anchor is in the viewer's viewport coordinates, not this surface's local
  // ones, so the zoom point follows the cursor over the picture.
  signal zoomStepped(int direction, real anchorX, real anchorY)
  signal historyCommitted()

  readonly property bool hasStrokes: root.strokes.length > 0
  // Keep the eraser available until the gesture commits. Losing the last
  // visible mark during a drag must not switch tools and cancel that drag.
  readonly property bool hasInk: root._committed.length > 0
  readonly property bool dirty: root.hasInk
  readonly property int historyIndex: root._history.index
  readonly property bool canUndo: root.historyIndex > 0
  readonly property bool canRedo: root.historyIndex < root._history.frames.length - 1
  readonly property bool textActive: root.textAnchor !== null
  readonly property var blurRects: root._blurRects()
  readonly property var previewBlurRect: root._previewBlurRect()
  readonly property bool hasBlur: root.blurRects.length > 0
  readonly property bool orderedBlur: root.photoSource.toString() !== ""
    && root._blurFollowsInk(root.strokes, root.preview)
  readonly property bool compositedPhotoReady: root.visible && root.composited
  readonly property bool exportOrderedBlur: root._blurFollowsInk(root._committed, null)

  readonly property real displayW: root.docWidth * root.viewScale
  readonly property real displayH: root.docHeight * root.viewScale
  readonly property real _longEdge: Math.max(1, root.docWidth, root.docHeight)
  // Large documents fit in a bounded preview texture. Small documents keep
  // enough backing pixels for smooth markup when the viewer magnifies them.
  readonly property real backingK: Math.max(1024 / root._longEdge,
    Math.min(1, 2048 / root._longEdge))

  width: Math.max(1, root.displayW)
  height: Math.max(1, root.displayH)
  x: root.centerX - root.width / 2
  y: root.centerY - root.height / 2
  rotation: root.imageRotation
  // Visibility is the image's, not the tool's: switching to pan must keep
  // committed ink on screen. The viewer gates the whole surface on edit mode.
  visible: root.docWidth > 0 && root.docHeight > 0

  // ---- blur layer ----
  //
  // The blurred plate is already the picture with its blur baked in. Each
  // committed region is a cropped copy of that plate at the region's document
  // rect; the document-space container scales with the image, and the root's
  // rotation carries the regions around with it. Keeping this below the ink
  // canvas is what makes blur a picture treatment: later strokes stay legible
  // above it.
  Item {
    id: blurLayer

    width: Math.max(1, root.docWidth)
    height: Math.max(1, root.docHeight)
    scale: root.viewScale
    transformOrigin: Item.TopLeft
    clip: true
    visible: !root.composited && root.blurPlateSource !== ""
      && (root.blurRects.length > 0 || root.previewBlurRect !== null)

    Repeater {
      model: root.blurRects

      delegate: BlurRegion {
        required property var modelData
        region: modelData
      }
    }

    BlurRegion { region: root.previewBlurRect }
  }

  component BlurRegion: Item {
    id: blurRegion

    required property var region

    visible: blurRegion.region !== null
    x: blurRegion.region?.x ?? 0
    y: blurRegion.region?.y ?? 0
    width: blurRegion.region?.w ?? 0
    height: blurRegion.region?.h ?? 0
    clip: true

    Image {
      // Preview drags change only the clip and translation. Every region
      // uses the same cached plate URL and keeps its decode size.
      source: blurRegion.visible ? root.blurPlateSource : ""
      x: -blurRegion.x - root.docOffsetX
      y: -blurRegion.y - root.docOffsetY
      width: root.blurPlateK > 0 ? implicitWidth / root.blurPlateK : 0
      height: root.blurPlateK > 0 ? implicitHeight / root.blurPlateK : 0
      asynchronous: true
      smooth: true
    }
  }

  component InkLayer: Canvas {
    id: ink

    property var marks: []
    property var draft: null
    readonly property string fontFamily: Ui.fontFamily
    readonly property real documentWidth: root.docWidth
    readonly property real documentHeight: root.docHeight

    width: Math.max(1, Math.round(ink.documentWidth * root.backingK))
    height: Math.max(1, Math.round(ink.documentHeight * root.backingK))
    transform: Scale {
      xScale: root.displayW / ink.width
      yScale: root.displayH / ink.height
    }
    visible: ink.marks.length > 0 || ink.draft !== null
    contextType: "2d"
    renderStrategy: Canvas.Immediate

    function repaint() {
      if (ink.available && ink.visible) ink.requestPaint()
    }

    onAvailableChanged: repaint()
    onVisibleChanged: repaint()
    onWidthChanged: repaint()
    onHeightChanged: repaint()
    onDocumentWidthChanged: repaint()
    onDocumentHeightChanged: repaint()
    onMarksChanged: repaint()
    onDraftChanged: repaint()
    onFontFamilyChanged: repaint()

    onPaint: {
      if (!(ink.documentWidth > 0 && ink.documentHeight > 0)) return
      const ctx = ink.getContext("2d")
      if (ctx === null) return
      ctx.setTransform(1, 0, 0, 1, 0, 0)
      ctx.clearRect(0, 0, ink.width, ink.height)
      ctx.setTransform(ink.width / ink.documentWidth, 0, 0, ink.height / ink.documentHeight, 0, 0)
      const opts = { fontFamily: ink.fontFamily }
      if (ink.draft !== null) Paint.paintStroke(ctx, ink.draft, opts)
      else Paint.paintStrokes(ctx, ink.marks, ink.marks.length, opts)
    }
  }

  InkLayer { marks: root.composited ? [] : root.strokes.filter(stroke => stroke.tool !== "blur") }
  InkLayer { draft: root.composited || root.preview?.tool === "blur" ? null : root.preview }

  Canvas {
    id: orderedInk

    readonly property real rasterScale: Math.min(1, 960 / root._longEdge)
    readonly property url source: root.orderedBlur ? root.photoSource : ""
    // The cached pixels are a crop of one exact source rectangle. Every input
    // to that cache has to invalidate it, not only the canvas's rounded size:
    // a crop restored at the same extent but a different origin changes no
    // width, yet must not keep the old pixels under the new frame.
    readonly property real documentWidth: root.docWidth
    readonly property real documentHeight: root.docHeight
    readonly property real documentOffsetX: root.docOffsetX
    readonly property real documentOffsetY: root.docOffsetY
    readonly property real documentPhotoWidth: root.photoWidth
    readonly property real documentPhotoHeight: root.photoHeight
    property url loadedSource
    property var committedPixels: null
    readonly property var history: root.strokes
    readonly property var draft: root.preview

    width: Math.max(1, Math.round(root.docWidth * rasterScale))
    height: Math.max(1, Math.round(root.docHeight * rasterScale))
    transform: Scale {
      xScale: root.displayW / orderedInk.width
      yScale: root.displayH / orderedInk.height
    }
    // Visible so the first paint can run; opacity keeps it out of the picture
    // until that paint has actually replaced the ordinary layers.
    visible: root.visible
    opacity: root.composited ? 1 : 0
    contextType: "2d"

    function repaint() {
      if (available && String(source) !== "" && isImageLoaded(source)) requestPaint()
    }

    function invalidateComposition() {
      committedPixels = null
      repaint()
    }

    onSourceChanged: {
      committedPixels = null
      root.composited = false
      if (String(loadedSource) !== "") unloadImage(loadedSource)
      loadedSource = source
      if (available && String(source) !== "") loadImage(source)
    }
    onAvailableChanged: {
      if (available && String(source) !== "") loadImage(source)
    }
    onVisibleChanged: repaint()
    onImageLoaded: repaint()
    onDocumentWidthChanged: invalidateComposition()
    onDocumentHeightChanged: invalidateComposition()
    onDocumentOffsetXChanged: invalidateComposition()
    onDocumentOffsetYChanged: invalidateComposition()
    onDocumentPhotoWidthChanged: invalidateComposition()
    onDocumentPhotoHeightChanged: invalidateComposition()
    onWidthChanged: invalidateComposition()
    onHeightChanged: invalidateComposition()
    onHistoryChanged: invalidateComposition()
    onDraftChanged: repaint()

    onPaint: {
      if (String(source) === "" || !isImageLoaded(source)) return
      const ctx = getContext("2d")
      if (ctx === null) return
      const sx = width / root.docWidth
      const sy = height / root.docHeight
      ctx.setTransform(1, 0, 0, 1, 0, 0)
      const committed = committedPixels
      if (committed === null) {
        ctx.clearRect(0, 0, width, height)
        ctx.setTransform(sx, 0, 0, sy, 0, 0)
        ctx.drawImage(source, -root.docOffsetX, -root.docOffsetY, root.photoWidth, root.photoHeight)
        root._paintOrdered(ctx, history, sx, sy, 0)
        committedPixels = ctx.getImageData(0, 0, width, height)
      } else {
        ctx.putImageData(committed, 0, 0, 0, 0, width, height)
        ctx.setTransform(sx, 0, 0, sy, 0, 0)
      }
      if (draft !== null) root._paintOrdered(ctx, [draft], sx, sy, 0)
      root.composited = true
    }
  }

  Shape {
    id: textOutline

    visible: root.textRect !== null
    x: (root.textRect?.x ?? 0) * root.viewScale
    y: (root.textRect?.y ?? 0) * root.viewScale
    width: (root.textRect?.w ?? 0) * root.viewScale
    height: (root.textRect?.h ?? 0) * root.viewScale

    ShapePath {
      strokeColor: Ui.solid("accent")
      strokeWidth: 1
      strokeStyle: ShapePath.DashLine
      dashPattern: [6, 4]
      fillColor: "transparent"

      PathLine { x: textOutline.width; y: 0 }
      PathLine { x: textOutline.width; y: textOutline.height }
      PathLine { x: 0; y: textOutline.height }
      PathLine { x: 0; y: 0 }
    }
  }

  // --- history ---
  function _record(next) {
    const frames = root._history.frames.slice(0, root.historyIndex + 1)
    frames.push(next)
    root._history = { frames: frames, index: frames.length - 1 }
    root.historyCommitted()
  }

  function undo() {
    if (!root.canUndo) return false
    root.cancelInteraction()
    root._history = { frames: root._history.frames, index: root._history.index - 1 }
    return true
  }

  function redo() {
    if (!root.canRedo) return false
    root.cancelInteraction()
    root._history = { frames: root._history.frames, index: root._history.index + 1 }
    return true
  }

  function discardRedo() {
    if (root.canRedo)
      root._history = {
        frames: root._history.frames.slice(0, root.historyIndex + 1),
        index: root.historyIndex
      }
  }

  function clear() {
    const cancelled = root.cancelInteraction()
    if (!root.hasStrokes) return cancelled
    root._record([])
    return true
  }

  function cancelInteraction() {
    const active = root.preview !== null || root._eraseDraft !== null
      || root.textStart !== null || root.textActive
    if (!active) return false
    root._preview = null
    root._eraseDraft = null
    root._cancelText()
    return true
  }

  function reset() {
    root.cancelInteraction()
    root._history = { frames: [[]], index: 0 }
  }

  // Paint every committed stroke at 1:1 for the viewer's export canvas.
  // The export canvas already establishes the rotation and the document
  // origin, so strokes land in image pixels with no offset or scale.
  function paint(ctx) {
    return Paint.paintStrokes(ctx, root._committed, root._committed.length, {
      offsetX: 0,
      offsetY: 0,
      scale: 1,
      fontFamily: Ui.fontFamily
    })
  }

  function _blurFollowsInk(marks, draft) {
    let hasInk = false
    for (const mark of marks) {
      if (mark.tool !== "blur") hasInk = true
      else if (hasInk) return true
    }
    return hasInk && root._blurRectOf(draft) !== null
  }

  function paintOrdered(ctx, angle) {
    root._paintOrdered(ctx, root._committed, 1, 1, angle)
  }

  function _paintOrdered(ctx, marks, sx, sy, angle) {
    const opts = { fontFamily: Ui.fontFamily }
    for (const mark of marks) {
      const region = root._blurRectOf(mark)
      if (region === null) Paint.paintStroke(ctx, mark, opts)
      else Blur.paint(ctx, region, root.docWidth, root.docHeight, sx, sy, angle)
    }
  }

  // --- crop steps ---
  // Cropping is a document edit: every history frame moves with the visible
  // origin, so undo/redo of later strokes stays in the same coordinate space.
  function _shiftStroke(stroke, dx, dy) {
    const next = Object.assign({}, stroke)
    const points = Array.isArray(stroke.points) ? stroke.points : []
    next.points = points.map(p => ({ x: Number(p.x) + dx, y: Number(p.y) + dy }))
    return next
  }

  function shiftDocument(dx, dy) {
    const sx = Number(dx) || 0
    const sy = Number(dy) || 0
    if (sx === 0 && sy === 0) return false
    // History frames share stroke objects. Transform each stroke once and
    // keep the same sharing in the new crop coordinate system.
    const shifted = new Map()
    const frames = root._history.frames.map(list => list.map(stroke => {
      if (!shifted.has(stroke)) shifted.set(stroke, root._shiftStroke(stroke, sx, sy))
      return shifted.get(stroke)
    }))
    root.cancelInteraction()
    root._history = { frames: frames, index: root._history.index }
    return true
  }

  function documentSnapshot() {
    return { history: root._history.frames, historyIndex: root._history.index }
  }

  function restoreDocumentSnapshot(snapshot) {
    if (snapshot === null || snapshot === undefined) return false
    root.cancelInteraction()
    const index = Math.max(0,
      Math.min(snapshot.history.length - 1, Number(snapshot.historyIndex) || 0))
    root._history = { frames: snapshot.history, index: index }
    return true
  }

  function _commit(stroke) {
    if (stroke === null || stroke === undefined) return false
    const next = root._committed.slice()
    next.push(stroke)
    root._record(next)
    return true
  }

  // --- pointer ---
  // Blur regions in document pixels. Blur is a filled shape rather than ink;
  // Paint.paintStroke skips it and this layer supplies the pixels instead.
  function _blurRectOf(stroke) {
    if (stroke === null || stroke === undefined || stroke.tool !== "blur") return null
    const pts = Array.isArray(stroke.points) ? stroke.points : []
    if (pts.length < 2) return null
    const r = Paint.normRect(pts[0].x, pts[0].y, pts[pts.length - 1].x, pts[pts.length - 1].y)
    if (!(r.w > 0) || !(r.h > 0)) return null
    return r
  }

  function _blurRects() {
    const out = []
    for (let i = 0; i < root.strokes.length; i++) {
      const r = root._blurRectOf(root.strokes[i])
      if (r !== null) out.push(r)
    }
    return out
  }

  function _previewBlurRect() {
    return root._blurRectOf(root.preview)
  }

  // Document point from surface-local pixels, clamped into the image.
  function _doc(x, y) {
    const k = root.viewScale > 0 ? root.viewScale : 1
    return {
      x: Math.max(0, Math.min(root.docWidth, x / k)),
      y: Math.max(0, Math.min(root.docHeight, y / k))
    }
  }

  function _begin(x, y) {
    if (!root.interactive || root.tool === "") return
    if (root.textAnchor !== null) {
      root._finishText(true)
      return
    }
    if (root.tool === "text") {
      const p = root._doc(x, y)
      root.textStart = p
      root.textEnd = p
      return
    }
    if (root.tool === "eraser") {
      root._eraseDraft = root._committed
      root._eraseAt(x, y)
      return
    }
    const p = root._doc(x, y)
    // A brush accumulates every sample. Every other tool is a start/end
    // shape: its preview starts with two copies of the press point, and each
    // move replaces the second one. One point alone would make every line,
    // arrow, rectangle and ellipse a zero-length drag with nothing to commit.
    root._preview = {
      tool: root.tool,
      color: root.ink,
      width: root.penWidth,
      points: root.tool === "brush" ? [p] : [p, p]
    }
  }

  function _extend(x, y) {
    if (root.textStart !== null) {
      root.textEnd = root._doc(x, y)
      return
    }
    if (root._eraseDraft !== null) {
      root._eraseAt(x, y)
      return
    }
    if (root.preview === null) return
    const p = root._doc(x, y)
    const pts = root.preview.points
    if (root.preview.tool === "brush") {
      const last = pts[pts.length - 1]
      if (p.x === last.x && p.y === last.y) return
      pts.push(p)
    } else {
      pts[pts.length - 1] = p
    }
    root._preview = {
      tool: root.preview.tool,
      color: root.preview.color,
      width: root.preview.width,
      points: pts
    }
  }

  function _end() {
    if (root.textStart !== null) {
      const start = root.textStart
      const rect = root.textRect
      root.textStart = null
      root.textEnd = null
      const scaledW = rect !== null ? rect.w * root.viewScale : 0
      const scaledH = rect !== null ? rect.h * root.viewScale : 0
      if (scaledW > 8 && scaledH > 8) root._openTextBox(rect)
      else root._openTextAt(start)
      return
    }
    if (root._eraseDraft !== null) {
      if (root._eraseDraft !== root._committed) root._record(root._eraseDraft)
      root._eraseDraft = null
      return
    }
    const s = root.preview
    if (s === null) return
    const pts = s.points
    const last = pts[pts.length - 1]
    const first = pts[0]
    const moved = Math.abs(last.x - first.x) + Math.abs(last.y - first.y)
    // Keep ordered compositing active through a blur's draft-to-history handoff.
    if (s.tool === "brush" ? pts.length > 1 : moved > 1.5) root._commit(s)
    root._preview = null
  }

  // Erase the topmost stroke under the pointer. A drag removes many in one
  // gesture but records a single history step on release.
  function _eraseAt(x, y) {
    const p = root._doc(x, y)
    const tol = 4 / (root.viewScale > 0 ? root.viewScale : 1)
    for (let i = root.strokes.length - 1; i >= 0; i--) {
      if (!Paint.hitStroke(root.strokes[i], p.x, p.y, tol)) continue
      const next = root.strokes.slice()
      next.splice(i, 1)
      root._eraseDraft = next
      return true
    }
    return false
  }

  MouseArea {
    id: pointer

    anchors.fill: parent
    enabled: root.interactive && root.tool !== "" && root.visible
    acceptedButtons: Qt.LeftButton
    hoverEnabled: true
    cursorShape: root.tool === "text" ? Qt.IBeamCursor : Qt.CrossCursor

    onPressed: function(mouse) {
      // No focus grab: the viewer's key handler owns the window shortcuts,
      // and a press that took focus away would leave them dead after the
      // first stroke. Text input takes focus for itself when it opens.
      root._begin(mouse.x, mouse.y)
    }
    onPositionChanged: function(mouse) {
      if (!pressed) return
      root._extend(mouse.x, mouse.y)
    }
    onReleased: function(mouse) {
      if (root.preview !== null || root.textStart !== null)
        root._extend(mouse.x, mouse.y)
      root._end()
    }
    onWheel: function(wheel) {
      if (wheel.angleDelta.y === 0) {
        wheel.accepted = false
        return
      }
      wheel.accepted = true
      const p = root.mapToItem(root.parent, wheel.x, wheel.y)
      root.zoomStepped(wheel.angleDelta.y > 0 ? 1 : -1, p.x, p.y)
    }
    onCanceled: root.cancelInteraction()
  }

  // --- text ---
  property var textAnchor: null

  function _openTextAt(p) {
    if (textField.visible) root._finishText(true)
    root.textBox = null
    root.textBoxFont = 0
    root.textAnchor = p
    textField.text = ""
  }

  // A dragged box gives the field its width and keeps the line inside the
  // height the user selected. The font follows the box height, matching the
  // export path; a plain click still uses the panel's text size.
  function _openTextBox(rect) {
    if (textField.visible) root._finishText(true)
    root.textBox = rect
    root.textBoxFont = Math.max(10, Math.min(120, Math.round(rect.h / 1.4)))
    root.textAnchor = { x: rect.x, y: rect.y }
    textField.text = ""
  }

  function _cancelText() {
    root.textStart = null
    root.textEnd = null
    root.textBox = null
    root.textBoxFont = 0
    root.textAnchor = null
    textField.text = ""
  }

  function _finishText(commit) {
    if (root.textAnchor === null) {
      root._cancelText()
      return
    }
    const value = String(textField.text)
    const anchor = root.textAnchor
    const size = root.textBoxFont > 0 ? root.textBoxFont : root.fontSize
    root._cancelText()
    if (commit !== true || value.trim() === "") return
    root._commit({
      tool: "text",
      color: root.ink,
      width: root.penWidth,
      points: [anchor],
      text: value,
      fontSize: size
    })
  }

  TextInput {
    id: textField

    visible: root.textActive
    z: 2
    // The anchor is a document point; the field grows from it in display
    // pixels so it reads at the zoom the image is shown at.
    readonly property real k: root.viewScale > 0 ? root.viewScale : 1
    readonly property real px: Math.max(1, Math.round(
      (root.textBoxFont > 0 ? root.textBoxFont : root.fontSize) * k))
    readonly property real wantedX: Math.max(0,
      (root.textAnchor !== null ? root.textAnchor.x : 0) * k)
    readonly property real wantedY: Math.max(0,
      (root.textAnchor !== null ? root.textAnchor.y : 0) * k)
    x: Math.min(wantedX, Math.max(0, root.width - width))
    y: Math.min(wantedY, Math.max(0, root.height - height))
    width: root.textBox !== null
      ? Math.max(8, Math.min(root.width - wantedX, root.textBox.w * k))
      : Math.min(Math.max(120, contentWidth + 24),
          Math.max(120, root.width - wantedX))
    height: root.textBox !== null
      ? Math.max(1, Math.min(root.height - wantedY, root.textBox.h * k))
      : Math.max(1, Math.round(px * 1.4))
    font.pixelSize: px
    clip: true
    font.family: Ui.fontFamily
    color: root.ink
    selectionColor: Ui.solid("accent")
    selectedTextColor: Ui.solid("background_0")
    horizontalAlignment: TextInput.AlignLeft
    verticalAlignment: TextInput.AlignTop
    Accessible.role: Accessible.EditableText
    Accessible.name: "Annotation text"

    onAccepted: root._finishText(true)
    onVisibleChanged: {
      if (visible) forceActiveFocus()
      else focus = false
    }
    Keys.onEscapePressed: function(event) {
      event.accepted = true
      root._finishText(false)
    }
  }

  onToolChanged: {
    if (root.textActive) root._finishText(true)
    root.cancelInteraction()
  }

  onInteractiveChanged: {
    if (!root.interactive) {
      if (root.textActive) root._finishText(true)
      root.cancelInteraction()
    }
  }

}
