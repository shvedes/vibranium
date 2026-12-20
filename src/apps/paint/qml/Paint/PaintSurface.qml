pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Shapes
import Vibranium.Common.Ui 1.0
import "PaintModel.js" as Model
import "PaintTools.js" as Tools

// The raster drawing surface. One transparent Canvas holds the committed
// artwork at the document's own resolution; the paper is a QML rectangle
// behind it, so an appearance switch never touches pixels. A live brush
// stroke is a GPU Shape and commits to the retained backing once, on release;
// shapes and spray previews are QML chrome rather than a second full-viewport
// canvas, so a drag does not upload a 4K buffer on every pointer sample.
//
// Saves are flattened over the current paper in a hidden export Canvas, which
// keeps JPG and PPM opaque without baking the paper into the editable raster.
Item {
  id: root
  objectName: "paintSurface"

  property int docWidth: 1920
  property int docHeight: 1080
  property string tool: "brush"
  property string ink: "#1d1d1d"
  property real brushSize: 6
  property string paper: "#f9fafb"

  // View state. offset is the document's top-left in this item; zoom maps
  // document pixels to screen pixels.
  property real zoom: 1
  property real offsetX: 0
  property real offsetY: 0
  property bool spaceHeld: false

  property int historyRevision: 0
  // A stable identity for the pixels at the current history position. The
  // window records the id a save wrote, so undoing back to that state can
  // clear the dirty flag again.
  property int _stateId: 0
  property int _stateSerial: 0
  readonly property int stateId: root._stateId
  readonly property int undoDepth: { void root.historyRevision; return root._undo.length }
  readonly property int redoDepth: { void root.historyRevision; return root._redo.length }
  readonly property bool canUndo: root.undoDepth > 0
  readonly property bool canRedo: root.redoDepth > 0
  // A blank sheet has nothing to clear; pending image work is represented by
  // _blank being false, so it still permits canceling the load. A queued clear
  // disables the action immediately, before the next Canvas frame lands.
  readonly property bool canClear: {
    // Read the gesture flag so a released stroke reevaluates this after its
    // queue append, which is an in-place array mutation with no change signal.
    void root._drawing
    return (!root._blank || root._queue.length > 0) && !root._clearPending
  }
  readonly property bool autoFit: root._autoFit
  function hasPendingWork() {
    return root._drawing || root._queue.length > 0
      || root._strokeCommitting || root._shapeCommitting
  }

  signal changed()
  signal picked(string color)
  signal imageFailed()
  signal imageAdopted()

  property var _undo: []
  property var _redo: []
  property bool _pendingReset: true
  property string _pendingImageUrl: ""
  readonly property bool imagePending: root._pendingImageUrl !== ""
  property int _pendingUndo: 0
  property int _pendingRedo: 0
  property var _queue: []
  property bool _autoFit: true

  // ---- pointer state ----
  property bool _drawing: false
  property bool _panning: false
  property real _panX: 0
  property real _panY: 0
  property real _lastX: 0
  property real _lastY: 0
  property real _startX: 0
  property real _startY: 0
  property real _hoverX: -1
  property real _hoverY: -1
  property var _stroke: null
  property var _strokePreviewPath: []
  property int _strokeGen: 0
  property bool _strokeCommitting: false
  property bool _shapeCommitting: false
  property var _preview: null
  property bool _shift: false
  property int _spraySeq: 0
  // A uniform raster is one whole-canvas fill away from any color: transparent
  // on a fresh sheet, or one known color after a whole-canvas bucket. Filling
  // a uniform sheet needs no full readback or scanline pass, only a fillRect.
  // The flags are part of the history position, so undo restores them.
  property bool _blank: true
  property string _uniformColor: ""
  property bool _clearPending: false
  // The spray overlay is cropped to its dab bounds, not the whole document.
  // The crop keeps a held spray from clearing and uploading a 4K buffer per
  // tick, and it is also what makes the first dab cheap to put on screen.
  property var _sprayBounds: null

  readonly property var shapeRect: root._preview === null ? null
    : root._previewRect(root._preview)
  readonly property var sprayRect: root._sprayBounds

  // Canvas only reports a successful image load. A malformed data URL would
  // otherwise leave the surface permanently waiting and input disabled, so a
  // bounded fallback retires the request.
  property Timer imageClock: Timer {
    interval: 8000
    repeat: false
    onTriggered: {
      if (root._pendingImageUrl === "") return
      const url = root._pendingImageUrl
      root._pendingImageUrl = ""
      try { art.unloadImage(url) } catch (e) { void e }
      root._blank = true
      root._uniformColor = ""
      root.imageFailed()
      root.changed()
    }
  }

  // Holding the spray must keep depositing dabs even when the pointer stops.
  // The timer runs only while a spray stroke is live; movement adds its own
  // samples between ticks.
  property Timer sprayClock: Timer {
    interval: 32
    repeat: true
    running: root._drawing && root._stroke !== null && root._stroke.kind === "spray"
    onTriggered: {
      if (root._stroke === null || root._stroke.kind !== "spray") return
      root._appendSpray(root._lastX, root._lastY, root._lastX, root._lastY)
    }
  }

  // Contextual readout for the bottom bar. The pointer is in item pixels; the
  // document pixel is only meaningful while it is over the sheet.
  readonly property bool cursorOnCanvas: root._hoverX >= 0 && root._hoverY >= 0
    && root._insideDoc(root.docX(root._hoverX), root.docY(root._hoverY))
  readonly property int cursorX: root.cursorOnCanvas
    ? Math.floor(root.docX(root._hoverX)) : -1
  readonly property int cursorY: root.cursorOnCanvas
    ? Math.floor(root.docY(root._hoverY)) : -1

  // ------------------------------------------------------------ view geometry

  function _fitZoom() {
    if (!(root.width > 0) || !(root.height > 0)) return 1
    const pad = 28
    return Math.max(0.02, Math.min(1,
      (root.width - pad * 2) / Math.max(1, root.docWidth),
      (root.height - pad * 2) / Math.max(1, root.docHeight)))
  }

  property real _viewProgress: 1
  property var _viewMove: null

  property NumberAnimation viewAnim: NumberAnimation {
    target: root
    property: "_viewProgress"
    from: 0
    to: 1
    duration: root._viewMove?.anchor ? Ui.fastMs : Ui.slowMs
    easing.type: root._viewMove?.anchor ? Easing.OutCubic : Easing.InOutCubic
    onFinished: root._finishViewMove()
  }

  on_ViewProgressChanged: root._applyViewFrame()

  property Connections viewMotion: Connections {
    target: MotionPolicy
    function onEnabledChanged() {
      if (!MotionPolicy.enabled) root._finishViewMove()
    }
  }

  function _stopViewMove() {
    viewAnim.stop()
    root._viewMove = null
  }

  function _applyViewFrame() {
    const move = root._viewMove
    if (move === null) return
    const t = root._viewProgress
    root.zoom = move.fromZoom + (move.toZoom - move.fromZoom) * t
    if (move.anchor !== null) {
      root.offsetX = move.anchor.screenX - move.anchor.docX * root.zoom
      root.offsetY = move.anchor.screenY - move.anchor.docY * root.zoom
    } else {
      root.offsetX = move.fromX + (move.toX - move.fromX) * t
      root.offsetY = move.fromY + (move.toY - move.fromY) * t
    }
  }

  function _finishViewMove() {
    if (root._viewMove === null) return
    root._viewProgress = 1
    root._stopViewMove()
  }

  function _moveView(toZoom, toX, toY, anchor) {
    root._stopViewMove()
    // A gesture gets a settled transform: animating under a live stroke would
    // move the sheet between pointer samples. This mirrors Canvas's camera.
    if (!MotionPolicy.enabled || root._drawing
        || Math.abs(toZoom - root.zoom) < 0.0001
          && (anchor !== null || Math.abs(toX - root.offsetX) < 0.0001
            && Math.abs(toY - root.offsetY) < 0.0001)) {
      root.zoom = toZoom
      if (anchor === null) {
        root.offsetX = toX
        root.offsetY = toY
      } else {
        root.offsetX = anchor.screenX - anchor.docX * toZoom
        root.offsetY = anchor.screenY - anchor.docY * toZoom
      }
      return
    }
    root._viewMove = {
      fromZoom: root.zoom, fromX: root.offsetX, fromY: root.offsetY,
      toZoom: toZoom, toX: toX, toY: toY, anchor: anchor
    }
    root._viewProgress = 0
    viewAnim.start()
  }

  function zoomFit() {
    // A resize while the pointer is down must not move the sheet between
    // samples; the window can fit again once the gesture is released.
    if (root._drawing) return
    root._stopViewMove()
    root._autoFit = true
    root.zoom = root._fitZoom()
    root._center()
  }

  function zoomFitAnimated() {
    const z = root._fitZoom()
    root._autoFit = true
    root._moveView(z, (root.width - root.docWidth * z) / 2,
      (root.height - root.docHeight * z) / 2, null)
  }

  function zoomReset() {
    root._stopViewMove()
    root._autoFit = false
    root.zoom = 1
    root._center()
  }

  function zoomResetAnimated() {
    root._autoFit = false
    root._moveView(1, (root.width - root.docWidth) / 2,
      (root.height - root.docHeight) / 2, null)
  }

  function _center() {
    root.offsetX = (root.width - root.docWidth * root.zoom) / 2
    root.offsetY = (root.height - root.docHeight * root.zoom) / 2
  }

  function _zoomAt(px, py, factor) {
    // The stroke's points and its screen-space preview share one transform.
    // Changing that transform mid-gesture would make the two disagree.
    if (root._drawing || root._panning) return
    const baseZoom = root._viewMove !== null ? root._viewMove.toZoom : root.zoom
    const next = Math.max(0.02, Math.min(16, baseZoom * factor))
    if (Math.abs(next - baseZoom) < 0.0001) return
    const dx = (px - root.offsetX) / root.zoom
    const dy = (py - root.offsetY) / root.zoom
    root._autoFit = false
    root._moveView(next, 0, 0, { docX: dx, docY: dy, screenX: px, screenY: py })
  }

  function docX(px) { return (px - root.offsetX) / root.zoom }
  function docY(py) { return (py - root.offsetY) / root.zoom }

  // Pointer panning lives on the surface, not in the MouseArea: the pointer
  // path, keyboard tests and any future affordance must agree on the camera.
  function beginPan(x, y) {
    if (root._drawing) return
    root._finishViewMove()
    root._autoFit = false
    root._panning = true
    root._panX = x
    root._panY = y
  }

  function panTo(x, y) {
    if (!root._panning) return false
    root.offsetX += x - root._panX
    root.offsetY += y - root._panY
    root._panX = x
    root._panY = y
    return true
  }

  function endPan() { root._panning = false }

  // ------------------------------------------------------------ document verbs

  // Clear the raster and its history without touching the view. A large-doc
  // clear uses this so it can keep the camera the user was painting with;
  // resetDocument adds the camera fit on top for a genuinely new document.
  function _resetRaster() {
    root._undo = []
    root._redo = []
    root._queue = []
    if (root._pendingImageUrl !== "") {
      try { art.unloadImage(root._pendingImageUrl) } catch (e) { void e }
    }
    root._pendingImageUrl = ""
    imageClock.stop()
    root._pendingUndo = 0
    root._pendingRedo = 0
    root._pendingReset = true
    root._spraySeq = 0
    root._stroke = null
    root._strokePreviewPath = []
    root._strokeCommitting = false
    root._shapeCommitting = false
    root._sprayBounds = null
    root._preview = null
    root._blank = true
    root._uniformColor = ""
    root._clearPending = false
    root._drawing = false
    root._panning = false
    root._stateId = 0
    root._stateSerial = 0
    root.historyRevision++
    art.requestPaint()
    // Prime the overlays while the sheet is empty: their scene-graph items
    // then exist before the first spray or shape, instead of being created in
    // the middle of a click.
    shapePreview.requestPaint()
    sprayPreview.requestPaint()
  }

  function resetDocument() {
    root._stopViewMove()
    root._resetRaster()
    root.zoomFit()
  }

  function undo() {
    if (root._drawing) return false
    // Commit anything still queued first: undo must target the operation the
    // user just released, not the one before it.
    root.flushArt()
    if (root._undo.length === 0) return false
    const entry = root._undo[root._undo.length - 1]
    // Publish the history position now; the pixels land on the next paint.
    // A save or dirty check in between sees the same state identity.
    root._stateId = Number(entry.beforeState) || 0
    root._pendingUndo++
    root.changed()
    art.requestPaint()
    return true
  }

  function redo() {
    if (root._drawing) return false
    root.flushArt()
    if (root._redo.length === 0) return false
    const entry = root._redo[root._redo.length - 1]
    root._stateId = Number(entry.afterState) || 0
    root._pendingRedo++
    root.changed()
    art.requestPaint()
    return true
  }

  function clearCanvas() {
    if (root._drawing || !root.canClear) return false
    // A clear supersedes a project image that is still decoding; otherwise
    // the late image would repaint over the cleared sheet.
    if (root._pendingImageUrl !== "") {
      root._resetRaster()
      return false
    }
    root.flushArt()
    // A clear is one undo step on ordinary documents; a very large raster is
    // not worth two full copies in the history budget, so it resets the
    // raster instead. Keep the current view: clearing pixels is not a reason
    // to move the camera.
    if (root.docWidth * root.docHeight <= 12000000) {
      root._clearPending = true
      root._queue.push({ kind: "clear" })
      art.requestPaint()
      return true
    }
    root._resetRaster()
    return false
  }

  function saveTo(path) {
    const target = String(path === undefined || path === null ? "" : path)
    if (target === "" || !exportArt.available || root._drawing) return false
    // Flush first: an image that finished decoding can be adopted here even
    // if its paint has not run yet. A still-decoding image leaves the pending
    // URL set and the save is refused below.
    if (!root.flushArt()) return false
    if (root._pendingImageUrl !== "") return false
    const size = Qt.size(Math.max(1, root.docWidth), Math.max(1, root.docHeight))
    // Canvas.save reuses its rendered surface when it is already clean; the
    // export canvas is not an item parent, so an artwork change does not mark
    // it dirty. Request a flatten before every save.
    exportArt.requestPaint()
    return exportArt.save(target, size)
  }

  // The transparent counterpart of saveTo for the session checkpoint: the
  // retained artwork canvas alone, with no paper flattened under it. The
  // guards match saveTo: never mid-stroke, never while an image load is
  // still pending, and committed operations are flushed first.
  function saveTransparentArtwork(path) {
    const target = String(path === undefined || path === null ? "" : path)
    if (target === "" || !art.available || root._drawing) return false
    if (!root.flushArt()) return false
    if (root._pendingImageUrl !== "") return false
    const size = Qt.size(Math.max(1, root.docWidth), Math.max(1, root.docHeight))
    art.requestPaint()
    return art.save(target, size)
  }

  function dataUrl() {
    if (!art.available || root._drawing) return ""
    if (!root.flushArt()) return ""
    if (root._pendingImageUrl !== "") return ""
    return art.toDataURL("image/png")
  }

  // The document-size owner is PaintWindow; this adoption path only replaces
  // the artwork. Assigning docWidth/docHeight here would break the binding
  // from the window and leave the surface at the old size on the next New.
  function loadArtwork(image) {
    root.resetDocument()
    root._pendingImageUrl = String(image ?? "")
    root._uniformColor = ""
    // An image-backed project is not blank even though its pixels have not
    // landed yet. An empty envelope is a blank sheet.
    root._blank = root._pendingImageUrl === ""
    if (root._pendingImageUrl !== "") {
      imageClock.restart()
      try {
        art.loadImage(root._pendingImageUrl)
      } catch (e) {
        const failedUrl = root._pendingImageUrl
        root._pendingImageUrl = ""
        try { art.unloadImage(failedUrl) } catch (ignored) { void ignored }
        root._blank = true
        root._uniformColor = ""
        imageClock.stop()
        root.imageFailed()
        root.changed()
        return
      }
      // A repeated project can reuse an image that is already decoded. In that
      // case imageLoaded has already fired; request the paint that adopts it.
      art.requestPaint()
    } else {
      imageClock.stop()
    }
  }

  // Convenience for a standalone surface (tests and previews) that owns its
  // own size. The app window uses loadArtwork and keeps the dimension state.
  function loadProject(width, height, image) {
    root.docWidth = Model.clampDimension(width)
    root.docHeight = Model.clampDimension(height)
    root.loadArtwork(image)
  }

  // ------------------------------------------------------------ painting

  function _pushUndo(entry) {
    entry.beforeState = root._stateId
    entry.afterState = ++root._stateSerial
    entry.beforeBlank = root._blank
    entry.beforeUniform = root._uniformColor
    if (entry.afterBlank === undefined) entry.afterBlank = false
    if (entry.afterUniform === undefined) entry.afterUniform = ""
    root._stateId = entry.afterState
    root._blank = entry.afterBlank === true
    root._uniformColor = String(entry.afterUniform ?? "")
    root._redo = []
    Model.pushHistory(root._undo, entry, Model.HISTORY_LIMIT, Model.HISTORY_BYTES)
    root.historyRevision++
    root.changed()
  }

  function _paintUniform(ctx, blank, color) {
    if (blank === true || String(color) === "") {
      ctx.clearRect(0, 0, root.docWidth, root.docHeight)
      return
    }
    ctx.save()
    ctx.fillStyle = String(color)
    ctx.fillRect(0, 0, root.docWidth, root.docHeight)
    ctx.restore()
  }

  function _tile(ctx, rect) {
    const r = Model.clampRect(rect, root.docWidth, root.docHeight)
    if (r === null) return null
    return { x: r.x, y: r.y, w: r.w, h: r.h, before: ctx.getImageData(r.x, r.y, r.w, r.h) }
  }

  function _after(ctx, rect) {
    const r = Model.clampRect(rect, root.docWidth, root.docHeight)
    if (r === null) return null
    return { x: r.x, y: r.y, w: r.w, h: r.h, data: ctx.getImageData(r.x, r.y, r.w, r.h) }
  }

  function _strokeColor() {
    return root.tool === "eraser" ? root.paper : root.ink
  }

  function _strokeWidth() {
    return Math.max(1, root.brushSize)
  }

  function _appendSpray(x0, y0, x1, y1) {
    const stroke = root._stroke
    if (stroke === null || stroke.kind !== "spray") return
    const radius = Math.max(1.5, stroke.width / 2)
    const distance = Math.sqrt(Math.pow(x1 - x0, 2) + Math.pow(y1 - y0, 2))
    const count = Tools.sprayCount(stroke.width, distance)
    const points = Model.sprayPoints(x0, y0, x1, y1,
      radius, count, root._spraySeq++)
    for (let i = 0; i < points.length; i++) {
      const point = points[i]
      stroke.dabs.push({ x: point.x, y: point.y, size: point.size })
    }
    stroke.bounds = Model.rectUnion(stroke.bounds,
      Model.expandRect(Model.normRect(x0, y0, x1, y1), radius + 3))
    root._sprayBounds = Model.clampRect(
      Model.expandRect(stroke.bounds, stroke.width / 2 + 3),
      root.docWidth, root.docHeight)
    sprayPreview.requestPaint()
  }

  // The shape preview paints on a document-resolution canvas cropped to the
  // shape's bounds, then scales with the view like the artwork. Painting in
  // screen pixels made the preview's stroke and antialiasing differ from the
  // committed raster, so a released rectangle or ellipse visibly jumped.
  function _previewRect(p) {
    if (p === null) return null
    return Model.clampRect(Model.expandRect(
      Model.normRect(p.x0, p.y0, p.x1, p.y1), p.width / 2 + 2),
      root.docWidth, root.docHeight)
  }

  function _process(ctx, op) {
    if (op.kind === "brushStroke") {
      const points = Array.isArray(op.points) ? op.points : []
      if (points.length === 0) return
      const bounds = Model.expandRect(Model.pointsBounds(points), op.width / 2 + 2)
      const tile = root._tile(ctx, bounds)
      if (tile === null) return
      ctx.save()
      ctx.strokeStyle = op.color
      ctx.fillStyle = op.color
      if (op.erase === true) ctx.globalCompositeOperation = "destination-out"
      ctx.lineWidth = op.width
      ctx.lineCap = "round"
      ctx.lineJoin = "round"
      if (points.length === 1) {
        ctx.beginPath()
        ctx.arc(points[0][0], points[0][1], op.width / 2, 0, Math.PI * 2)
        ctx.fill()
      } else {
        ctx.beginPath()
        ctx.moveTo(points[0][0], points[0][1])
        for (let i = 1; i < points.length; i++) ctx.lineTo(points[i][0], points[i][1])
        ctx.stroke()
      }
      ctx.restore()
      const box = { x: tile.x, y: tile.y, w: tile.w, h: tile.h }
      root._pushUndo({
        label: op.label,
        tiles: [tile],
        after: root._after(ctx, box),
        afterBlank: false,
        afterUniform: ""
      })
      if (root._strokeCommitting && root._stroke !== null
          && root._stroke.gen === op.gen) {
        root._stroke = null
        root._strokePreviewPath = []
        root._strokeCommitting = false
      }
      return
    }
    if (op.kind === "sprayStroke") {
      const dabs = Array.isArray(op.dabs) ? op.dabs : []
      if (dabs.length === 0) return
      const bounds = Model.expandRect(op.bounds, op.width / 2 + 3)
      const tile = root._tile(ctx, bounds)
      if (tile === null) return
      ctx.save()
      ctx.beginPath()
      ctx.rect(tile.x, tile.y, tile.w, tile.h)
      ctx.clip()
      ctx.fillStyle = op.color
      ctx.globalAlpha = 0.9
      for (let i = 0; i < dabs.length; i++) {
        const dab = dabs[i]
        ctx.fillRect(Math.round(dab.x), Math.round(dab.y), dab.size, dab.size)
      }
      ctx.restore()
      const box = { x: tile.x, y: tile.y, w: tile.w, h: tile.h }
      root._pushUndo({
        label: op.label,
        tiles: [tile],
        after: root._after(ctx, box),
        afterBlank: false,
        afterUniform: ""
      })
      if (root._strokeCommitting && root._stroke !== null
          && root._stroke.gen === op.gen) {
        root._stroke = null
        root._strokePreviewPath = []
        root._strokeCommitting = false
        root._sprayBounds = null
        sprayPreview.requestPaint()
      }
      return
    }
    if (op.kind === "shape") {
      const b = op.bounds
      const tile = root._tile(ctx, Model.expandRect(b, op.width / 2 + 2))
      ctx.save()
      ctx.strokeStyle = op.color
      ctx.lineWidth = op.width
      ctx.lineCap = "round"
      ctx.lineJoin = "round"
      ctx.beginPath()
      if (op.shape === "line") {
        ctx.moveTo(op.x0, op.y0)
        ctx.lineTo(op.x1, op.y1)
      } else if (op.shape === "rect") {
        ctx.rect(b.x, b.y, b.w, b.h)
      } else {
        // Qt's Context2D ellipse takes the bounding box (x, y, w, h), not the
        // HTML5 (centerX, centerY, radiusX, radiusY,...) signature. Passing
        // the center and half-size drew the shape in the lower-right quadrant
        // of the dragged box and made it crawl as the box grew.
        ctx.ellipse(b.x, b.y, b.w, b.h)
      }
      ctx.stroke()
      ctx.restore()
      if (tile !== null) {
        const box = { x: tile.x, y: tile.y, w: tile.w, h: tile.h }
        root._pushUndo({
          label: op.label,
          tiles: [tile],
          after: root._after(ctx, box),
          afterBlank: false,
          afterUniform: ""
        })
      }
      // The committed shape is now in the raster. Drop the overlay only after
      // that paint, so release cannot blink between preview and pixels.
      if (root._shapeCommitting) {
        root._preview = null
        root._shapeCommitting = false
        shapePreview.requestPaint()
      }
      return
    }
    if (op.kind === "fill") {
      // A uniform sheet needs no flood fill at all: the bucket would repaint
      // every pixel with the same opaque rectangle. This covers a fresh sheet,
      // a just-cleared sheet, and refilling a previous whole-canvas fill. It
      // must survive undo, so the uniform flags are stored per history entry.
      if (root._blank || root._uniformColor !== "") {
        if (!root._blank
            && root._uniformColor.toLowerCase() === String(op.color).toLowerCase())
          return
        root._paintUniform(ctx, false, op.color)
        root._pushUndo({
          label: "Fill",
          tiles: [],
          uniformFill: true,
          afterBlank: false,
          afterUniform: op.color
        })
        return
      }
      const image = ctx.getImageData(0, 0, root.docWidth, root.docHeight)
      const result = Model.floodFill(image, op.x, op.y, op.color, 24, 1)
      if (result.changed === 0) return
      const bounds = result.bounds
      const tile = root._tile(ctx, bounds)
      // Only the changed rectangle is opaque fill; write that crop instead of
      // clearing and re-uploading the whole document for a small bucket.
      ctx.drawImage(image, bounds.x, bounds.y, bounds.w, bounds.h,
        bounds.x, bounds.y, bounds.w, bounds.h)
      // When the flood covered the whole document, the result is a known flat
      // color; redo can repaint it without a second full-document snapshot.
      const uniformAfter = result.changed === root.docWidth * root.docHeight
      if (tile !== null) {
        const entry = {
          label: "Fill",
          tiles: [tile],
          afterBlank: false,
          afterUniform: uniformAfter ? op.color : ""
        }
        if (!uniformAfter) entry.after = root._after(ctx, result.bounds)
        root._pushUndo(entry)
      }
      return
    }
    if (op.kind === "pick") {
      const pixel = ctx.getImageData(Math.floor(op.x), Math.floor(op.y), 1, 1)
      const d = pixel.data
      if (d[3] === 0) root.picked(root.paper)
      else root.picked(Model.rgbaToHex(d[0], d[1], d[2]))
      return
    }
    if (op.kind === "clear") {
      root._clearPending = false
      const whole = { x: 0, y: 0, w: root.docWidth, h: root.docHeight }
      const before = root._tile(ctx, whole)
      ctx.clearRect(0, 0, root.docWidth, root.docHeight)
      // The after state of a clear is known: fully transparent. Recording a
      // second full-document snapshot would double its history cost for no
      // information, so redo replays the clear from this flag.
      if (before !== null)
        root._pushUndo({
          label: "Clear",
          tiles: [before],
          afterBlank: true,
          afterUniform: ""
        })
      else {
        root._blank = true
        root._uniformColor = ""
      }
      return
    }
  }

  // Qt's Context2D.putImageData has been a no-op for CanvasImageData for years
  // (QTBUG-53770), while drawImage accepts the same object and writes the
  // mutated pixels. Undo/redo restore a tile, so clear it first: the artwork
  // is transparent, and source-over alone would leave undone ink behind.
  function _blit(ctx, image, x, y) {
    if (image === null || image === undefined) return
    ctx.clearRect(x, y, image.width, image.height)
    ctx.drawImage(image, x, y)
  }

  function paintExport() {
    if (!exportArt.available) return
    const ctx = exportArt.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, root.docWidth, root.docHeight)
    ctx.fillStyle = root.paper
    ctx.fillRect(0, 0, root.docWidth, root.docHeight)
    if (art.available) ctx.drawImage(art, 0, 0)
  }

  function paintArt() {
    if (!art.available) return
    const ctx = art.getContext("2d")
    if (ctx === null) return
    root._paintPending(ctx)
  }

  // Apply every committed operation before a caller reads the raster. Canvas
  // requests are asynchronous; saving or undoing immediately after a release
  // must not race the queued stroke.
  function flushArt() {
    if (!art.available) return false
    const ctx = art.getContext("2d")
    if (ctx === null) return false
    root._paintPending(ctx)
    return true
  }

  function _paintPending(ctx) {
    if (root._pendingReset) {
      ctx.clearRect(0, 0, root.docWidth, root.docHeight)
      root._pendingReset = false
    }
    if (root._pendingImageUrl !== "" && art.isImageLoaded(root._pendingImageUrl)) {
      const url = root._pendingImageUrl
      root._pendingImageUrl = ""
      imageClock.stop()
      ctx.clearRect(0, 0, root.docWidth, root.docHeight)
      ctx.drawImage(url, 0, 0)
      // The project image is baked into the raster now; keeping the decoded
      // data URL in Canvas's image cache would retain a second full bitmap for
      // every project opened in this session.
      try { art.unloadImage(url) } catch (e) { void e }
      root.imageAdopted()
    }
    // `undo` flushes the queue before it queues itself, so a released
    // stroke is already in history by the time pendingUndo runs. Everything
    // queued after that call (for example the picker that samples the result)
    // must run after the restore, not before it.
    while (root._pendingUndo > 0) {
      root._pendingUndo--
      const entry = root._undo.pop()
      if (!entry) break
      if (entry.uniformFill === true) {
        root._paintUniform(ctx, entry.beforeBlank === true, entry.beforeUniform)
      } else {
        for (let i = entry.tiles.length - 1; i >= 0; i--) {
          const tile = entry.tiles[i]
          root._blit(ctx, tile.before, tile.x, tile.y)
        }
      }
      root._blank = entry.beforeBlank === true
      root._uniformColor = String(entry.beforeUniform ?? "")
      root._stateId = Number(entry.beforeState) || 0
      root._redo.push(entry)
      root.historyRevision++
      root.changed()
    }
    while (root._pendingRedo > 0) {
      root._pendingRedo--
      const entry = root._redo.pop()
      if (!entry) break
      if (entry.afterBlank === true) {
        ctx.clearRect(0, 0, root.docWidth, root.docHeight)
      } else if (entry.afterUniform !== undefined && entry.afterUniform !== "") {
        root._paintUniform(ctx, false, entry.afterUniform)
      } else if (entry.after && entry.after.data) {
        root._blit(ctx, entry.after.data, entry.after.x, entry.after.y)
      }
      root._blank = entry.afterBlank === true
      root._uniformColor = String(entry.afterUniform ?? "")
      root._stateId = Number(entry.afterState) || 0
      root._undo.push(entry)
      root.historyRevision++
      root.changed()
    }
    if (root._queue.length > 0) {
      const queue = root._queue
      root._queue = []
      for (let i = 0; i < queue.length; i++) root._process(ctx, queue[i])
    }
  }

  // ------------------------------------------------------------ gestures

  function _insideDoc(x, y) {
    return x >= 0 && y >= 0 && x < root.docWidth && y < root.docHeight
  }

  function beginAt(x, y, shift) {
    // The pending project image replaces the raster on its load edge. Drawing
    // before that edge would be erased by the image that lands afterwards.
    if (root._pendingImageUrl !== "") return
    // A gesture starts on one settled zoom, like Canvas: never draw against a
    // transform that is still gliding under the pointer.
    if (root._viewMove !== null) root._finishViewMove()
    // Retire the previous release before a new gesture owns the preview and
    // the raster. Otherwise a just-released brush can still be on screen while
    // a shape drag starts, or vice versa.
    if (root.hasPendingWork() || root._pendingUndo > 0 || root._pendingRedo > 0)
      root.flushArt()
    const dx = root.docX(x)
    const dy = root.docY(y)
    root._shift = shift === true
    if (!root._insideDoc(dx, dy)) return
    root._startX = dx
    root._startY = dy
    root._lastX = dx
    root._lastY = dy
    if (root.tool === "spray") {
      root._drawing = true
      root._strokeGen++
      // A previous spray may still be committing; its crop must not leak into
      // the new stroke's preview bounds.
      root._sprayBounds = null
      root._stroke = {
        kind: "spray",
        gen: root._strokeGen,
        label: "Spray",
        width: root._strokeWidth(),
        color: root._strokeColor(),
        dabs: [],
        bounds: null
      }
      root._strokeCommitting = false
      root._appendSpray(dx, dy, dx, dy)
      root.changed()
      return
    }
    if (root.tool === "fill") {
      // The commit edge marks the document dirty, and a no-op bucket leaves it
      // clean. Uniformity is settled when the operation paints, after any
      // earlier queued work has updated the blank/flat-color state.
      root._queue.push({ kind: "fill", x: dx, y: dy, color: root.ink })
      art.requestPaint()
      return
    }
    if (root.tool === "picker") {
      root._queue.push({ kind: "pick", x: dx, y: dy })
      art.requestPaint()
      return
    }
    if (root.tool === "line" || root.tool === "rect" || root.tool === "ellipse") {
      root._drawing = true
      root._shapeCommitting = false
      root._preview = { shape: root.tool, x0: dx, y0: dy, x1: dx, y1: dy,
        width: root._strokeWidth(), color: root.ink }
      shapePreview.requestPaint()
      return
    }
    root._drawing = true
    root._strokeGen++
    root._stroke = {
      kind: "brush",
      gen: root._strokeGen,
      label: root.tool === "eraser" ? "Erase" : (root.tool === "pencil" ? "Pencil" : "Brush"),
      erase: root.tool === "eraser",
      width: root._strokeWidth(),
      color: root._strokeColor(),
      points: [[dx, dy]]
    }
    root._strokeCommitting = false
    root._strokePreviewPath = [Qt.point(x, y)]
    // A stroke is a document change from its first sample, so closing the
    // window mid-stroke still asks about the pixels already on screen.
    root.changed()
  }

  function moveTo(x, y, shift) {
    const dx = root.docX(x)
    const dy = root.docY(y)
    if (root._drawing && root._preview !== null) {
      root._shift = shift === true
      let nx = dx
      let ny = dy
      if (root._shift) {
        if (root._preview.shape === "line") {
          const p = Model.constrainLine(root._startX, root._startY, dx, dy)
          nx = p.x
          ny = p.y
        } else {
          const p = Model.squareCorner(root._startX, root._startY, dx, dy)
          nx = p.x
          ny = p.y
        }
      }
      root._preview = Object.assign({}, root._preview, { x1: nx, y1: ny })
      // A command pressed before the pointer release ends the gesture at this
      // sample. Track the constrained preview endpoint, not the press point.
      root._lastX = nx
      root._lastY = ny
      shapePreview.requestPaint()
      return
    }
    if (!root._drawing || root._stroke === null) return
    // The live stroke owns its kind. A tool shortcut pressed mid-stroke must
    // not turn a spray's point feed into a brush path (or vice versa).
    if (root._stroke.kind === "spray") {
      root._appendSpray(root._lastX, root._lastY, dx, dy)
      root._lastX = dx
      root._lastY = dy
      return
    }
    // Brush, pencil and eraser stay in a GPU Shape until release. The raster
    // Canvas is touched once for the whole stroke, not once per sample.
    root._stroke.points.push([dx, dy])
    root._strokePreviewPath = root._strokePreviewPath.concat(Qt.point(x, y))
    root._lastX = dx
    root._lastY = dy
  }

  function endAt(x, y, shift) {
    if (!root._drawing) return
    if (root._preview !== null) {
      root.moveTo(x, y, shift)
      const p = root._preview
      const bounds = Model.normRect(p.x0, p.y0, p.x1, p.y1)
      root._queue.push({
        kind: "shape", shape: p.shape, x0: p.x0, y0: p.y0, x1: p.x1, y1: p.y1,
        bounds: bounds, width: p.width, color: p.color,
        label: p.shape === "line" ? "Line" : p.shape === "rect" ? "Rectangle" : "Ellipse"
      })
      // Keep the exact preview up until the Canvas has the committed stroke;
      // clearing it here would expose one empty frame at release.
      root._shapeCommitting = true
      root._drawing = false
      art.requestPaint()
      return
    }
    if (root._stroke !== null && root._stroke.kind === "spray") {
      const lastX = root._lastX
      const lastY = root._lastY
      if (lastX !== root.docX(x) || lastY !== root.docY(y))
        root._appendSpray(lastX, lastY, root.docX(x), root.docY(y))
      const stroke = root._stroke
      root._queue.push({
        kind: "sprayStroke", dabs: stroke.dabs, bounds: stroke.bounds,
        width: stroke.width, color: stroke.color, label: stroke.label,
        gen: stroke.gen
      })
      // Keep the overlay up until the Canvas has the committed dabs; otherwise
      // the spray can blink off for the frame before cooperative painting.
      root._strokeCommitting = true
      root._drawing = false
      art.requestPaint()
      return
    }
    if (root._stroke !== null && root._stroke.kind === "brush") {
      const last = root._stroke.points[root._stroke.points.length - 1]
      if (!last || last[0] !== root.docX(x) || last[1] !== root.docY(y))
        root.moveTo(x, y, shift)
      const stroke = root._stroke
      root._queue.push({
        kind: "brushStroke", points: stroke.points, width: stroke.width,
        color: stroke.color, label: stroke.label, gen: stroke.gen,
        erase: stroke.erase === true
      })
      // Keep the Shape up until the Canvas has the committed pixels; otherwise
      // the stroke can blink off for the frame before cooperative painting.
      root._strokeCommitting = true
      root._drawing = false
      art.requestPaint()
      return
    }
    root._drawing = false
  }

  function cancelGesture() {
    root._drawing = false
    root._panning = false
    root._preview = null
    root._stroke = null
    root._strokePreviewPath = []
    root._strokeCommitting = false
    root._shapeCommitting = false
    root._sprayBounds = null
    root._clearPending = false
    root._queue = []
    shapePreview.requestPaint()
    sprayPreview.requestPaint()
    // The cancelled gesture may have been the only pending change. Let the
    // window recompute dirty from the still-current state id.
    root.changed()
  }

  // End a pointer gesture at its last sample. Commands that read or replace
  // the document call this first so a shortcut pressed with the button still
  // down cannot save or undo a half-drawn shape.
  function finishGesture() {
    if (!root._drawing) return false
    root.endAt(root._lastX * root.zoom + root.offsetX,
      root._lastY * root.zoom + root.offsetY, false)
    return true
  }

  // ------------------------------------------------------------ view

  clip: true


  onWidthChanged: if (root._autoFit) root.zoomFit()
  onHeightChanged: if (root._autoFit) root.zoomFit()
  Component.onCompleted: {
    root.zoomFit()
    // Build the overlay textures while the window is still settling, not on
    // the first pointer press.
    shapePreview.requestPaint()
    sprayPreview.requestPaint()
  }

  Rectangle {
    id: paperSheet

    x: root.offsetX
    y: root.offsetY
    width: Math.max(1, root.docWidth * root.zoom)
    height: Math.max(1, root.docHeight * root.zoom)
    color: root.paper
    visible: root.docWidth > 0 && root.docHeight > 0
  }

  Canvas {
    id: art
    objectName: "paintArtCanvas"

    width: Math.max(1, root.docWidth)
    height: Math.max(1, root.docHeight)
    x: root.offsetX
    y: root.offsetY
    scale: root.zoom
    transformOrigin: Item.TopLeft
    visible: root.docWidth > 0 && root.docHeight > 0
    // Commits happen once per gesture, not per pointer sample. Immediate makes
    // a save see the just-released stroke instead of racing a queued frame.
    renderStrategy: Canvas.Immediate
    // A pixel grid at high zoom reads as the drawing, not as blur.
    smooth: root.zoom < 1
    onPaint: root.paintArt()
    onImageLoaded: art.requestPaint()
  }

  // Hidden compositor: the artwork is transparent, so every file save gets the
  // current paper underneath it. Canvas.save forces this canvas to paint.
  Canvas {
    id: exportArt
    objectName: "paintExportCanvas"

    width: Math.max(1, root.docWidth)
    height: Math.max(1, root.docHeight)
    visible: false
    renderStrategy: Canvas.Immediate
    onPaint: root.paintExport()
  }

  // The live brush stroke is a GPU Shape in screen coordinates. The retained
  // Canvas receives the entire path once, on release.
  Shape {
    id: brushPreview

    anchors.fill: parent
    visible: (root._drawing || root._strokeCommitting) && root._stroke !== null
      && root._stroke.kind === "brush" && root._strokePreviewPath.length > 1
    z: 3

    ShapePath {
      fillColor: "transparent"
      strokeColor: root._stroke !== null ? root._stroke.color : "transparent"
      // Match the committed Canvas exactly: the raster stores the width in
      // document pixels, then the whole artwork is scaled by zoom. Clamping
      // this preview to a screen pixel made a thin pen look fatter while
      // dragging than the downscaled result after release.
      strokeWidth: root._stroke !== null
        ? root._stroke.width * root.zoom : 1
      capStyle: ShapePath.RoundCap
      joinStyle: ShapePath.RoundJoin
      PathPolyline { path: root._strokePreviewPath }
    }
  }

  // Spray paints on a document-resolution canvas cropped to its dab bounds,
  // then the item is scaled to the view. The committed raster uses this same
  // fillRect path, so releasing cannot make the dots change size or snap to
  // screen pixels. The item is always present and only fades in, so the first
  // dab cannot expose a transparent frame over the sheet.
  Canvas {
    id: sprayPreview
    objectName: "paintSprayPreview"

    readonly property var rect: root.sprayRect
    readonly property bool active: (root._drawing || root._strokeCommitting)
      && root._stroke !== null && root._stroke.kind === "spray"

    x: root.offsetX + (rect === null ? 0 : rect.x * root.zoom)
    y: root.offsetY + (rect === null ? 0 : rect.y * root.zoom)
    width: Math.max(1, rect === null ? 1 : rect.w)
    height: Math.max(1, rect === null ? 1 : rect.h)
    scale: root.zoom
    transformOrigin: Item.TopLeft
    smooth: root.zoom < 1
    visible: root.docWidth > 0 && root.docHeight > 0
    // A nonzero idle opacity keeps the overhead canvas in the render list so
    // its texture exists before the first dab; at 1x1 and fully transparent
    // the cost is nil.
    opacity: active ? 1 : 0.0001
    z: 3
    renderStrategy: Canvas.Immediate
    onPaint: root.paintSprayPreview()
    onWidthChanged: requestPaint()
    onHeightChanged: requestPaint()
  }

  function paintSprayPreview() {
    const ctx = sprayPreview.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, sprayPreview.width, sprayPreview.height)
    const stroke = root._stroke
    const rect = root.sprayRect
    if (stroke === null || stroke.kind !== "spray" || rect === null
        || stroke.dabs.length === 0) return
    ctx.save()
    ctx.translate(-rect.x, -rect.y)
    ctx.fillStyle = stroke.color
    ctx.globalAlpha = 0.9
    for (let i = 0; i < stroke.dabs.length; i++) {
      const dab = stroke.dabs[i]
      ctx.fillRect(Math.round(dab.x), Math.round(dab.y), dab.size, dab.size)
    }
    ctx.restore()
  }

  // A click has no segment to stroke, so show its round cap as one dot.
  Rectangle {
    visible: (root._drawing || root._strokeCommitting) && root._stroke !== null
      && root._stroke.kind === "brush" && root._strokePreviewPath.length === 1
    z: 4
    x: root._strokePreviewPath.length > 0
      ? root._strokePreviewPath[0].x - width / 2 : 0
    y: root._strokePreviewPath.length > 0
      ? root._strokePreviewPath[0].y - height / 2 : 0
    // Same document-pixel width as the released round cap; no 2px floor.
    width: root._stroke !== null ? root._stroke.width * root.zoom : 1
    height: width
    radius: width / 2
    color: root._stroke !== null ? root._stroke.color : "transparent"
  }

  // Line, rectangle and ellipse previews paint at document resolution on a
  // crop of the shape bounds and scale with the view. The stroke and its
  // antialiasing are therefore exactly what the release will commit; the
  // preview's document-space crop is what keeps a drag from repainting the
  // whole sheet.
  Canvas {
    id: shapePreview
    objectName: "paintShapePreview"

    readonly property var rect: root.shapeRect

    x: root.offsetX + (rect === null ? 0 : rect.x * root.zoom)
    y: root.offsetY + (rect === null ? 0 : rect.y * root.zoom)
    width: Math.max(1, rect === null ? 1 : rect.w)
    height: Math.max(1, rect === null ? 1 : rect.h)
    scale: root.zoom
    transformOrigin: Item.TopLeft
    smooth: root.zoom < 1
    visible: root.docWidth > 0 && root.docHeight > 0
    // Same priming trick as the spray overlay: never let the first shape be
    // the frame that creates the canvas node.
    opacity: root._preview !== null ? 1 : 0.0001
    z: 2
    renderStrategy: Canvas.Immediate
    onPaint: root.paintShapePreview()
    onWidthChanged: requestPaint()
    onHeightChanged: requestPaint()
  }

  function paintShapePreview() {
    const ctx = shapePreview.getContext("2d")
    if (ctx === null) return
    ctx.clearRect(0, 0, shapePreview.width, shapePreview.height)
    const p = root._preview
    const rect = root.shapeRect
    if (p === null || rect === null) return
    const b = Model.normRect(p.x0, p.y0, p.x1, p.y1)
    ctx.save()
    ctx.translate(-rect.x, -rect.y)
    ctx.strokeStyle = p.color
    ctx.lineWidth = p.width
    ctx.lineCap = "round"
    ctx.lineJoin = "round"
    ctx.beginPath()
    if (p.shape === "line") {
      ctx.moveTo(p.x0, p.y0)
      ctx.lineTo(p.x1, p.y1)
    } else if (p.shape === "rect") {
      ctx.rect(b.x, b.y, b.w, b.h)
    } else {
      // Qt's Context2D ellipse takes the bounding box (x, y, w, h).
      ctx.ellipse(b.x, b.y, b.w, b.h)
    }
    ctx.stroke()
    ctx.restore()
  }

  MouseArea {
    id: pointer
    objectName: "paintPointer"

    anchors.fill: parent
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton
    cursorShape: root._panning || root.spaceHeld ? Qt.ClosedHandCursor
      : (root.tool === "picker" ? Qt.PointingHandCursor : Qt.CrossCursor)

    onPositionChanged: function(mouse) {
      root._hoverX = mouse.x
      root._hoverY = mouse.y
      if (root.panTo(mouse.x, mouse.y)) return
      if (mouse.buttons & Qt.LeftButton) root.moveTo(mouse.x, mouse.y, mouse.modifiers & Qt.ShiftModifier)
    }
    onPressed: function(mouse) {
      root._hoverX = mouse.x
      root._hoverY = mouse.y
      const pan = mouse.button === Qt.MiddleButton || root.spaceHeld
      if (pan) {
        root.beginPan(mouse.x, mouse.y)
        return
      }
      if (mouse.button !== Qt.LeftButton) return
      root.beginAt(mouse.x, mouse.y, mouse.modifiers & Qt.ShiftModifier)
    }
    onReleased: function(mouse) {
      if (root._panning) {
        root.endPan()
        return
      }
      if (mouse.button !== Qt.LeftButton) return
      if (root._drawing)
        root.endAt(mouse.x, mouse.y, mouse.modifiers & Qt.ShiftModifier)
    }
    onCanceled: {
      if (root._panning) {
        root.endPan()
        return
      }
      if (root._preview !== null) root.cancelGesture()
      else if (root._drawing && root._stroke !== null)
        root.endAt(root._lastX * root.zoom + root.offsetX,
          root._lastY * root.zoom + root.offsetY, false)
    }
    onExited: {
      root._hoverX = -1
      root._hoverY = -1
      // A release outside the surface never reaches this item, so a pan ends
      // here instead of leaving the cursor stuck in pan mode.
      if (root._panning) {
        root.endPan()
        return
      }
      // A stroke is finished at its last sample so it is committed and
      // undoable; an unfinished shape has no committed pixels and is dropped.
      if (root._preview !== null) root.cancelGesture()
      else if (root._drawing)
        root.endAt(root._lastX * root.zoom + root.offsetX,
          root._lastY * root.zoom + root.offsetY, false)
    }
    onWheel: function(wheel) {
      root._zoomAt(wheel.x, wheel.y, wheel.angleDelta.y > 0 ? 1.15 : 1 / 1.15)
      wheel.accepted = true
    }
  }
}
