pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "CanvasModel.js" as Model
import "../../../common/image/CanvasTheme.js" as Theme

// The drawing surface. It owns pointer state and paint output; every durable
// change goes through the host's edit transaction so undo has one owner.
Item {
  id: root

  property var host: null
  property bool spaceHeld: false
  property bool textEditing: false
  property string editingId: ""

  readonly property int revision: root.host !== null ? root.host.revision : 0
  readonly property string pageId: root.host !== null ? root.host.pageId : ""
  readonly property real camX: root.host !== null ? root.host.camX : 0
  readonly property real camY: root.host !== null ? root.host.camY : 0
  readonly property real zoom: root.host !== null ? root.host.zoom : 1
  readonly property string tool: root.host !== null ? root.host.tool : "select"
  readonly property string geo: root.host !== null ? root.host.geo : "rectangle"
  readonly property var selection: root.host !== null ? root.host.selection : []
  readonly property bool grid: root.host !== null ? root.host.grid : false
  readonly property bool dark: root.host !== null ? root.host.dark : false
  readonly property string drawFamily: root.host !== null ? root.host.drawFamily : "Patrick Hand"


  property bool _mode: false
  property string _modeName: ""
  property var _startWorld: null
  property var _lastWorld: null
  property var _startScreen: null
  property var _startCamera: null
  property var _baseShapes: null
  property var _baseBindings: null
  property var _startBounds: null
  property real _startRotation: 0
  property var _handle: null
  property var _draft: null
  property var _marquee: null
  // The Select tool pans on empty canvas the way Hand does. These two carry
  // only that path: a press with nothing under it may still turn out to be a
  // plain click, which clears the selection on release instead of on press.
  property bool _panSelect: false
  property bool _panMoved: false
  property bool _changed: false
  property real _pinchBase: 1
  property real _pinchLast: 1
  property var _imageRequested: ({})
  property var _laser: []
  property string _laserColor: ""
  property var _patternCache: ({})
  property var _patternLoading: ({})
  property int _laserSeq: 0
  property bool _editorLoading: false
  property bool _editorClosing: false
  // Text boxes and the frame-title popup edit one line; notes and shape
  // labels are boxes, so their editors wrap.
  readonly property bool _editorNoWrap: _editorShape?.type === "text" || root._editorPopup
  readonly property var _editorShape: {
    void root.revision
    const shape = root.editingId === "" ? null : Model.shapeById(root.document(), root.editingId)
    return shape === null ? null : {
      type: shape.type, size: shape.size, font: shape.font, color: shape.color,
      fontScale: shape.fontScale, x: shape.x, y: shape.y, w: shape.w, h: shape.h
    }
  }
  readonly property real _editorFontSize: root._editorShape?.type === "text"
    ? Model.textFontSize(root._editorShape) : Theme.labelSize(root._editorShape?.size)
  property int _editorGeneration: 0
  // The frame-title editor is chrome, not a shape-sized text box; it gets
  // padding around the one line instead of hugging the popup border.
  readonly property bool _editorPopup: root._editorShape?.type === "frame"
  // True while the open editor belongs to a text box that was spawned by the
  // current gesture. An empty box from that gesture can be cancelled whole.
  property bool _editorFresh: false
  property string _freshTextId: ""
  // The spawn-to-editor hand-off defers one tick; until the editor opens the
  // provisional box must not paint selection handles around itself.
  property bool _spawnPending: false
  signal editingChanged(bool editing)

  // Access the live host document directly. A cached `var` copy detached on
  // tab switches: after newTab() the surface kept the empty document from the
  // instant of activation, so selection handles and paints never saw the
  // shapes added to the real tab.
  function document() { return root.host !== null ? root.host.doc : null }


  onWidthChanged: root._viewChanged()
  onHeightChanged: root._viewChanged()
  onRevisionChanged: canvas.requestPaint()
  onSelectionChanged: canvas.requestPaint()
  onToolChanged: canvas.requestPaint()
  onPageIdChanged: canvas.requestPaint()
  // The grid is a tiled texture below the drawing, so the camera handlers
  // and pointer moves only repaint the shape canvas. The tile geometry is
  // bound to camX/camY/zoom and moves on the scene graph without a repaint.
  onCamXChanged: canvas.requestPaint()
  onCamYChanged: canvas.requestPaint()
  onZoomChanged: canvas.requestPaint()
  // Repaint with the new palette in one frame. A cross-fade painted the old
  // and new palette together, which doubled the alpha of translucent strokes
  // and made drawings visibly flash as they switched themes.
  onDarkChanged: canvas.requestPaint()
  onDrawFamilyChanged: canvas.requestPaint()

  // Built from the primitives on every call instead of caching a view object:
  // camera change handlers fire before dependent bindings re-evaluate, so a
  // bound object can still describe the previous camera inside those handlers.
  function currentView() {
    return {
      width: root.width,
      height: root.height,
      camX: root.camX,
      camY: root.camY,
      zoom: root.zoom
    }
  }

  function _viewChanged() {
    if (root.host !== null) root.host.setViewSize(root.width, root.height)
    canvas.requestPaint()
  }

  function worldAt(x, y) { return Model.screenToWorld(root.currentView(), x, y) }

  function _snap(value) {
    if (root.host === null || root.host.grid !== true || root.document() === null) return value
    const step = Math.max(1, Number(root.document().gridSize) || 10)
    return Math.round(value / step) * step
  }

  function _begin(label) {
    if (root.host === null) return
    root.host.beginEdit(label)
    root._changed = false
  }

  function _touch() {
    if (root.host === null) return
    root._changed = true
    root.host.touch()
  }

  function _commit() {
    if (root.host === null) return
    if (root._changed) root.host.commitEdit()
    else root.host.cancelEdit()
    root._changed = false
    root._draft = null
  }

  // Hand, Space and middle-button all start the same camera pan. Select uses
  // it too when the press lands on empty canvas; `fromSelect` distinguishes
  // that origin so a click can still clear the selection on release.
  function _beginPan(x, y, fromSelect) {
    root._mode = true
    root._modeName = "pan"
    root._panSelect = fromSelect
    root._panMoved = false
    root._startScreen = { x: x, y: y }
    root._startCamera = { x: root.camX, y: root.camY }
  }

  function _resetDrag() {
    root._mode = false
    root._modeName = ""
    root._handle = null
    root._draft = null
    root._marquee = null
    root._startBounds = null
    root._baseShapes = null
    root._baseBindings = null
    root._startWorld = null
    root._lastWorld = null
    root._startScreen = null
    root._startCamera = null
    root._panSelect = false
    root._panMoved = false
  }

  function _applyDefaultStyle(s) {
    if (root.host !== null) root.host.applyDefaultStyle(s)
    return s
  }

  // ---------------------------------------------------------------- pointer

  MouseArea {
    id: area

    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
    hoverEnabled: true
    cursorShape: root._modeName === "pan" ? Qt.ClosedHandCursor
      : root.spaceHeld || root.tool === "hand" ? Qt.OpenHandCursor
      : root.tool === "select" ? Qt.ArrowCursor : Qt.CrossCursor

    onPressed: mouse => root.press(mouse.x, mouse.y, mouse.button, mouse.modifiers)
    onPositionChanged: mouse => { if (pressed) root.move(mouse.x, mouse.y, mouse.modifiers) }
    onReleased: mouse => root.release(mouse.x, mouse.y, mouse.modifiers)
    onDoubleClicked: mouse => root.doubleClick(mouse.x, mouse.y)
    onCanceled: root.cancelGesture()

    onWheel: wheel => {
      if (root.host === null) return
      const dy = wheel.angleDelta.y !== 0 ? wheel.angleDelta.y : wheel.pixelDelta.y
      const factor = Math.pow(1.0018, dy)
      root.host.zoomAt(wheel.x, wheel.y, factor)
      wheel.accepted = true
    }
  }

  PinchHandler {
    id: pinch

    acceptedDevices: PointerDevice.TouchScreen | PointerDevice.TouchPad
    target: null
    onActiveChanged: {
      if (active) {
        root._pinchBase = root.zoom
        root._pinchLast = 1
      }
    }
    onScaleChanged: {
      if (!active) return
      const ratio = pinch.scale / Math.max(0.001, root._pinchLast)
      root._pinchLast = pinch.scale
      const p = pinch.centroid.position
      if (root.host !== null) root.host.zoomAt(p.x, p.y, ratio)
    }
  }

  Rectangle {
    anchors.fill: parent
    color: Theme.palette(root.dark).background

    // Match the shape cross-fade below, so a theme switch changes the page
    // colour on the same clock as the document.
    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnimation {
        duration: MotionPolicy.scaled(220)
        easing.type: Easing.OutCubic
      }
    }
  }

  // The dot grid is a tiled texture instead of a per-frame path of dot
  // rectangles. The tile is scaled by a fractional factor derived from the
  // current zoom, so the lattice stays exactly on the world intersections
  // while it grows and shrinks; only the tile's phase moves with panning.
  // A dot-size class is chosen from the spacing, so the points stay legible
  // instead of turning into dust when zoomed in.
  Item {
    id: gridLayer
    objectName: "canvasGridLayer"

    anchors.fill: parent
    clip: true
    // A zoomed-out canvas still needs a grid. The fine lattice disappears
    // below six screen pixels, so coarsen it by whole world steps until the
    // spacing is legible again; the dots continue to land on real grid
    // intersections instead of an invented screen lattice.
    visible: root.grid && root.document() !== null

    readonly property real gridSize: {
      void root.revision
      return root.document() !== null
        ? Math.max(1, Number(root.document().gridSize) || 10) : 10
    }
    readonly property real rawStep: gridLayer.gridSize * Math.max(0.001, root.zoom)
    readonly property real stepFactor: Math.max(1,
      Math.ceil(6 / Math.max(0.001, gridLayer.rawStep)))
    readonly property real step: gridLayer.rawStep * gridLayer.stepFactor
    readonly property real dotFade: 1
    readonly property real originX: gridLayer.width / 2 - root.camX * Math.max(0.001, root.zoom)
    readonly property real originY: gridLayer.height / 2 - root.camY * Math.max(0.001, root.zoom)
    readonly property real unit: gridLayer.step / 256
    readonly property real sheetW: (gridLayer.width + 2 * gridLayer.step) / gridLayer.unit
    readonly property real sheetH: (gridLayer.height + 2 * gridLayer.step) / gridLayer.unit
    // Put a tile centre on the world origin, then pull the sheet back by
    // whole tiles so it still covers the viewport from a negative origin.
    readonly property real phaseX: -(((gridLayer.step / 2 - gridLayer.originX)
      % gridLayer.step) + gridLayer.step) % gridLayer.step
    readonly property real phaseY: -(((gridLayer.step / 2 - gridLayer.originY)
      % gridLayer.step) + gridLayer.step) % gridLayer.step

    // Dot diameter fraction per spacing class. Each class covers a 1.5x
    // range of spacing; the point grows from roughly 1.6 pixels at 100% to
    // 3.8 pixels at 400%, and the class change never moves a dot centre.
    readonly property var dotFractions: [0.164, 0.140, 0.115, 0.095, 0.078, 0.064]
    readonly property int dotClass: {
      const raw = Math.log(gridLayer.step / 9) / Math.log(1.5)
      return Math.max(0, Math.min(5, Math.floor(raw)))
    }
    // A sparse high-zoom lattice needs more ink than the dense one at 100%,
    // or the points read as dust. The extra fades in with the spacing.
    readonly property real dotOpacity: Math.min(root.dark ? 0.9 : 0.76,
      (root.dark ? 0.66 : 0.52) + Math.max(0, gridLayer.step - 9) * 0.012)
      * gridLayer.dotFade
    readonly property string dotColor: String(Theme.palette(root.dark).grid)

    function tileUrl(index) {
      const radius = Math.max(0.5, gridLayer.dotFractions[index] * 128)
      const svg = "<svg xmlns='http://www.w3.org/2000/svg' width='256' height='256'"
        + " viewBox='0 0 256 256'><circle cx='128' cy='128' r='"
        + radius.toFixed(2) + "' fill='" + gridLayer.dotColor + "'/></svg>"
      return "data:image/svg+xml;utf8," + encodeURIComponent(svg)
    }

    Repeater {
      model: 6

      delegate: Image {
        required property int index

        visible: index === gridLayer.dotClass
        x: gridLayer.phaseX
        y: gridLayer.phaseY
        width: gridLayer.sheetW
        height: gridLayer.sheetH
        transformOrigin: Item.TopLeft
        scale: gridLayer.unit
        source: gridLayer.tileUrl(index)
        fillMode: Image.Tile
        smooth: true
        opacity: gridLayer.dotOpacity
      }
    }
  }

  Canvas {
    id: canvas

    anchors.fill: parent
    renderStrategy: Canvas.Immediate
    contextType: "2d"
    onPaint: root.paintCanvas()
    // A loaded image only unlocks patterns that were not available yet;
    // patterns already cached stay valid, so an imported photo must not
    // throw every fill pattern away and rebuild it on the next frame.
    onImageLoaded: requestPaint()
    onAvailableChanged: if (available) requestPaint()
    Component.onCompleted: requestPaint()
  }

  // ---------------------------------------------------------------- paint

  // Images are loaded by the Canvas item, not by the 2D context: this Qt build
  // exposes drawImage(url), isImageLoaded(url) and imageLoaded on the Canvas,
  // while Context2D has no loader at all.
  function _loadImages() {
    if (root.document() === null || root.document().assets === undefined) return
    for (const id in root.document().assets) {
      const asset = root.document().assets[id]
      const src = asset ? asset.src : ""
      if (src === "" || root._imageRequested[src] || canvas.isImageLoaded(src)) continue
      root._imageRequested[src] = true
      canvas.loadImage(src)
    }
  }

  function _patternFor(ctx, hex, tile) {
    const url = Model.patternUrl(hex, tile)
    if (canvas.isImageLoaded(url)) {
      let pattern = root._patternCache[url]
      if (pattern === undefined) {
        pattern = ctx.createPattern(url, "repeat")
        const next = Object.assign({}, root._patternCache)
        next[url] = pattern
        root._patternCache = next
      }
      return pattern
    }
    if (root._patternLoading[url] !== true) {
      const next = Object.assign({}, root._patternLoading)
      next[url] = true
      root._patternLoading = next
      canvas.loadImage(url)
    }
    return null
  }

  function paintCanvas() {
    if (root.host === null || root.document() === null) return
    const ctx = canvas.getContext("2d")
    if (ctx === null) return
    const palette = Theme.palette(root.dark)
    // The page colour and the dot grid are ordinary items below this canvas;
    // clearing instead of filling leaves them visible and keeps every shape
    // repaint to one transparent layer. Reset first: the transform left by
    // the previous frame must not shift the clear rectangle.
    ctx.save()
    ctx.setTransform(1, 0, 0, 1, 0, 0)
    ctx.clearRect(0, 0, canvas.width, canvas.height)
    ctx.restore()
    root._loadImages()
    const options = {
      background: false,
      drawFamily: root.drawFamily,
      editingId: root.textEditing ? root.editingId : "",
      loadImage: src => {
        if (root._imageRequested[src] === true) return
        root._imageRequested[src] = true
        canvas.loadImage(src)
      },
      imageLoaded: src => canvas.isImageLoaded(src),
      patternFor: (hex, tile) => root._patternFor(ctx, hex, tile)
    }
    Model.paint(ctx, root.document(), root.pageId, root.currentView(), palette, options)
    root._paintMarquee(ctx, palette)
    root._paintSelection(ctx, palette)
    root._paintLaser(ctx, palette)
  }

  function _paintMarquee(ctx, palette) {
    if (root._marquee === null) return
    const m = root._marquee
    const x = Math.min(m.x0, m.x1)
    const y = Math.min(m.y0, m.y1)
    const w = Math.abs(m.x1 - m.x0)
    const h = Math.abs(m.y1 - m.y0)
    ctx.save()
    ctx.setTransform(1, 0, 0, 1, 0, 0)
    ctx.fillStyle = palette.brushFill
    ctx.strokeStyle = palette.brushLine
    ctx.lineWidth = 1
    ctx.fillRect(x, y, w, h)
    ctx.strokeRect(x + 0.5, y + 0.5, Math.max(0, w - 1), Math.max(0, h - 1))
    ctx.restore()
  }

  function handlePositions() {
    if (root.document() === null || root.selection.length === 0) return []
    const b = Model.selectionBounds(root.document(), root.selection)
    if (b === null) return []
    const p = Model.worldToScreen(root.currentView(), b.x, b.y)
    const w = b.w * root.zoom
    const h = b.h * root.zoom
    const mx = p.x + w / 2, my = p.y + h / 2
    const list = [
      { id: "nw", x: p.x, y: p.y },
      { id: "n", x: mx, y: p.y },
      { id: "ne", x: p.x + w, y: p.y },
      { id: "e", x: p.x + w, y: my },
      { id: "se", x: p.x + w, y: p.y + h },
      { id: "s", x: mx, y: p.y + h },
      { id: "sw", x: p.x, y: p.y + h },
      { id: "w", x: p.x, y: my }
    ]
    if (root.selection.length === 1) list.push({ id: "rotate", x: mx, y: p.y - 26 })
    return list
  }

  function _paintSelection(ctx, palette) {
    if (root.document() === null || root.selection.length === 0) return
    // The editor frame is the one box for text: a second selection frame
    // behind it would show two rectangles for one shape. While a spawn is
    // waiting for its editor the provisional box stays unadorned too.
    if (root.textEditing || root._spawnPending) return
    const b = Model.selectionBounds(root.document(), root.selection)
    if (b === null) return
    const p = Model.worldToScreen(root.currentView(), b.x, b.y)
    const w = b.w * root.zoom
    const h = b.h * root.zoom
    ctx.save()
    ctx.setTransform(1, 0, 0, 1, 0, 0)
    ctx.strokeStyle = palette.selection
    ctx.lineWidth = 1.5
    if (typeof ctx.setLineDash === "function") ctx.setLineDash([5, 4])
    ctx.strokeRect(p.x + 0.5, p.y + 0.5, Math.max(0, w - 1), Math.max(0, h - 1))
    if (typeof ctx.setLineDash === "function") ctx.setLineDash([])
    const handles = root.handlePositions()
    for (let i = 0; i < handles.length; i++) {
      const handle = handles[i]
      if (handle.id === "rotate") {
        ctx.beginPath()
        ctx.moveTo(handle.x, handle.y + 9)
        ctx.lineTo(handle.x, p.y)
        ctx.stroke()
        ctx.beginPath()
        ctx.arc(handle.x, handle.y, 6, 0, Math.PI * 2)
        ctx.fillStyle = Ui.solid("background_0")
        ctx.fill()
        ctx.strokeStyle = palette.selection
        ctx.stroke()
        continue
      }
      ctx.fillStyle = Ui.solid("background_0")
      ctx.fillRect(handle.x - 4, handle.y - 4, 8, 8)
      ctx.strokeStyle = palette.selection
      ctx.strokeRect(handle.x - 4, handle.y - 4, 8, 8)
    }
    ctx.restore()
  }

  function _paintLaser(ctx, palette) {
    if (root._laser.length < 2) return
    ctx.save()
    ctx.setTransform(1, 0, 0, 1, 0, 0)
    ctx.lineCap = "round"
    ctx.lineJoin = "round"
    const now = Date.now()
    for (let i = 1; i < root._laser.length; i++) {
      const a = root._laser[i - 1]
      const b = root._laser[i]
      const age = (now - b.t) / 650
      if (age >= 1) continue
      ctx.globalAlpha = Math.max(0, 1 - age)
      ctx.strokeStyle = root._laserColor !== "" ? root._laserColor : palette.laser
      ctx.lineWidth = 2.5
      ctx.beginPath()
      ctx.moveTo(a.x, a.y)
      ctx.lineTo(b.x, b.y)
      ctx.stroke()
    }
    ctx.restore()
  }

  Timer {
    id: laserTimer
    interval: 45
    repeat: true
    running: root._laser.length > 1
    onTriggered: {
      const now = Date.now()
      const next = []
      for (let i = 0; i < root._laser.length; i++)
        if (now - root._laser[i].t < 700) next.push(root._laser[i])
      root._laser = next
      if (next.length < 2) running = false
      canvas.requestPaint()
    }
  }

  // ---------------------------------------------------------------- press

  function _handleAt(x, y) {
    const handles = root.handlePositions()
    for (let i = 0; i < handles.length; i++) {
      const h = handles[i]
      if (Math.abs(x - h.x) <= 8 && Math.abs(y - h.y) <= 8) return h
    }
    return null
  }

  // The precise hit test follows a stroke, so the inside of an unfilled freehand
  // loop (or a text whose box has not caught up with its glyphs) is empty. For
  // the select tool the object's own box is also a drag target: press inside it
  // and the first move moves the object instead of rubber-banding a marquee
  // over it. The walk descends into groups and frames, so an object inside a
  // container answers for its own area instead of only for its exact ink.
  function _boundsAt(s, world, tol) {
    if (s === null || s === undefined || s.locked) return null
    const doc = root.document()
    const kids = Model.childrenOf(doc, s.id)
    for (let i = kids.length - 1; i >= 0; i--) {
      const hit = root._boundsAt(kids[i], world, tol)
      if (hit !== null) return hit
    }
    const b = Model.shapeBounds(doc, s)
    if (b !== null && Model.pointInRect(world, b, tol)) return s.id
    return null
  }

  function _boundsHit(world) {
    if (root.document() === null) return null
    const tops = Model.topLevelShapes(root.document(), root.pageId)
    const tol = 2 / Math.max(0.001, root.zoom)
    for (let i = tops.length - 1; i >= 0; i--) {
      const hit = root._boundsAt(tops[i], world, tol)
      if (hit !== null) return hit
    }
    return null
  }

  function _selectionOwns(id) {
    if (root.selection.indexOf(id) !== -1) return true
    const doc = root.document()
    for (let i = 0; i < root.selection.length; i++) {
      if (Model.descendants(doc, root.selection[i]).indexOf(id) !== -1) return true
    }
    return false
  }

  function _objectHit(world) {
    let hit = Model.hitTest(root.document(), root.pageId, world, Math.max(4, 8 / root.zoom))
    if (hit === null) hit = root._boundsHit(world)
    return hit
  }

  function _topLevelId(id) {
    const doc = root.document()
    let s = Model.shapeById(doc, id)
    while (s !== null && s.parent && s.parent !== root.pageId) {
      const parent = Model.shapeById(doc, s.parent)
      if (parent === null) break
      s = parent
    }
    return s !== null ? s.id : id
  }

  function _selectionFrontIndex() {
    const tops = Model.topLevelShapes(root.document(), root.pageId)
    const selectedTops = []
    for (let i = 0; i < root.selection.length; i++)
      selectedTops.push(root._topLevelId(root.selection[i]))
    let front = -1
    for (let i = 0; i < tops.length; i++) {
      if (selectedTops.indexOf(tops[i].id) !== -1)
        front = Math.max(front, Number(tops[i].index) || 0)
    }
    return front
  }

  function _hitIsAboveSelection(id) {
    if (id === null || root._selectionOwns(id)) return false
    const doc = root.document()
    const topId = root._topLevelId(id)
    const tops = Model.topLevelShapes(doc, root.pageId)
    let hitIndex = -1
    for (let i = 0; i < tops.length; i++) {
      if (tops[i].id === topId) { hitIndex = Number(tops[i].index) || 0; break }
    }
    return hitIndex > root._selectionFrontIndex()
  }

  function _bindTargetAt(world, excludeId) {
    if (root.document() === null) return ""
    const hit = Model.hitTest(root.document(), root.pageId, world, Math.max(4, 8 / root.zoom))
    if (hit === null || hit === excludeId) return ""
    const s = Model.shapeById(root.document(), hit)
    return s !== null && s.type !== "arrow" ? hit : ""
  }

  // A tool must not leave an invisible or unusably thin object behind. Notes
  // and frames are meant to hold content, images need a visible thumbnail,
  // and geometry needs enough area to show its outline and handles.
  function _minCreateSize(kind) {
    if (kind === "note") return { w: 40, h: 40 }
    if (kind === "frame") return { w: 40, h: 30 }
    if (kind === "geo") return { w: 10, h: 10 }
    if (kind === "image") return { w: 24, h: 24 }
    if (kind === "text") return { w: 20, h: 20 }
    return { w: 1, h: 1 }
  }

  function press(x, y, button, modifiers) {
    if (root.host === null) return
    if (root.textEditing) root.commitEditor()
    // The window's content owns the key parser; a canvas press makes sure
    // that parser, not a control clicked earlier, receives Delete and the
    // tool keys.
    if (typeof root.host.focusCanvas === "function") root.host.focusCanvas()
    // Start the gesture on one settled scale. A wheel zoom still easing would
    // otherwise map the first points of a stroke through a moving camera and
    // visibly warp it.
    if (button === Qt.LeftButton && !root.spaceHeld && root.tool !== "hand"
        && typeof root.host.beginStroke === "function") root.host.beginStroke()
    const world = root.worldAt(x, y)
    if (button === Qt.MiddleButton || root.spaceHeld || root.tool === "hand") {
      root._beginPan(x, y, false)
      return
    }
    if (button === Qt.RightButton) {
      root.host.requestContextMenu(x, y, world)
      return
    }
    // A creation tool always starts a new object, even on top of an existing
    // one or its selection box. godraw works this way: the tool owns the
    // press until its gesture ends, then hands the new object back to Select
    // with its box showing.
    if (root.tool === "select") {
      const pointerHit = root._objectHit(world)
      const handle = root._handleAt(x, y)
      // A handle belongs to the current selection, not to the whole canvas.
      // If a visible foreground object is above that selection, the click
      // must select the foreground object rather than resize the background
      // through its handle. Handles remain unconditional over empty space and
      // over the selected object's own descendants.
      if (handle !== null
          && !root._hitIsAboveSelection(pointerHit)) {
        root._mode = true
        root._modeName = handle.id === "rotate" ? "rotate" : "resize"
        root._handle = handle
        root._startWorld = world
        root._startBounds = Model.selectionBounds(root.document(), root.selection)
        root._baseShapes = Model.clone(root.document().shapes)
        root._baseBindings = Model.clone(root.document().bindings)
        if (root.selection.length === 1) {
          const s = Model.shapeById(root.document(), root.selection[0])
          root._startRotation = s !== null ? s.rotation : 0
        }
        root._begin(handle.id === "rotate" ? "Rotate" : "Resize")
        return
      }
      // Resolve the object under the pointer before consulting the active
      // selection's rectangle. A selected background can cover a foreground
      // object; if its selection owned the press first, clicking the visible
      // foreground shape moved the hidden one instead. Precise hits win, then
      // the topmost bounding box (so hollow shapes keep their interior), and
      // only then does the selection rectangle get its empty-space move.
      const shift = (modifiers & Qt.ShiftModifier) !== 0
      const selected = !shift && root.selection.length > 0
        ? Model.selectionBounds(root.document(), root.selection) : null
      // The selection's own box is a drag target before anything painted
      // behind it. A hollow selected object therefore moves from its area even
      // when an object underneath fills that point. Objects above the
      // selection still win, and a child of the selection keeps its own click.
      if (selected !== null && Model.pointInRect(world, selected, 2)
          && !root._selectionOwns(pointerHit)
          && !root._hitIsAboveSelection(pointerHit)) {
        if ((modifiers & Qt.AltModifier) !== 0) root.host.duplicateSelection()
        root._startMove(world)
        return
      }
      const hit = pointerHit
      if (hit !== null) {
        if (shift) {
          root.host.toggleSelection(hit)
          return
        }
        if (!root.selection.includes(hit)) root.host.select([hit], false)
        if ((modifiers & Qt.AltModifier) !== 0) root.host.duplicateSelection()
        root._startMove(world)
        return
      }
      // Nothing under the pointer: drag pans the page, exactly like Hand.
      // The selection clears only if the gesture finishes without moving, so
      // panning from an empty area keeps the current selection intact.
      root._beginPan(x, y, true)
      return
    }
    if (root.tool === "eraser") {
      root._baseShapes = Model.clone(root.document().shapes)
      root._baseBindings = Model.clone(root.document().bindings)
      root._begin("Erase")
      root._eraseAt(world)
      root._mode = true
      root._modeName = "erase"
      return
    }
    if (root.tool === "text" || root.tool === "note") {
      // Drag first, create on release. The marquee is the live footprint of
      // the text box or note, so its final screen area can become its size
      // instead of every new object being a fixed 200px square.
      root._startWorld = { x: root._snap(world.x), y: root._snap(world.y) }
      root._lastWorld = world
      root._mode = true
      root._modeName = root.tool === "text" ? "create-text" : "create-note"
      root._marquee = { x0: x, y0: y, x1: x, y1: y }
      canvas.requestPaint()
      return
    }
    if (root.tool === "image") {
      root.host.pickImage({ x: root._snap(world.x), y: root._snap(world.y) })
      return
    }
    if (root.tool === "laser") {
      const chosen = root.host !== null ? root.host.styleSnapshot().color : "red"
      root._laserColor = Theme.swatch(Theme.palette(root.dark), chosen).solid
      root._laser = [{ x: x, y: y, t: Date.now() }]
      root._mode = true
      root._modeName = "laser"
      laserTimer.running = true
      return
    }

    // Shape-creating tools all add the live shape once and mutate it in
    // place until release; the host transaction is the undo boundary.
    root._begin("Draw")
    let s = null
    if (root.tool === "draw" || root.tool === "highlight") {
      s = Model.addShape(root.document(), root.tool, {
        page: root.pageId, parent: root.pageId, x: world.x, y: world.y,
        points: [{ x: world.x, y: world.y, p: 0.5 }]
      })
    } else if (root.tool === "arrow") {
      s = Model.addShape(root.document(), "arrow", {
        page: root.pageId, parent: root.pageId,
        start: { x: world.x, y: world.y }, end: { x: world.x, y: world.y }
      })
    } else if (root.tool === "line") {
      s = Model.addShape(root.document(), "line", {
        page: root.pageId, parent: root.pageId,
        linePoints: [
          { id: "p1", index: 0, x: world.x, y: world.y },
          { id: "p2", index: 1, x: world.x, y: world.y }
        ]
      })
    } else if (root.tool === "frame") {
      s = Model.addShape(root.document(), "frame", {
        page: root.pageId, parent: root.pageId, x: world.x, y: world.y, w: 0, h: 0
      })
    } else if (root.tool === "geo") {
      s = Model.addShape(root.document(), "geo", {
        page: root.pageId, parent: root.pageId, geo: root.geo,
        x: world.x, y: world.y, w: 0, h: 0
      })
    }
    if (s !== null) {
      if (s.type !== "frame") root._applyDefaultStyle(s)
      if (s.type === "geo" || s.type === "frame") {
        s.x = root._snap(world.x)
        s.y = root._snap(world.y)
      }
      root._draft = s
      root._mode = true
      root._modeName = "create"
      root._startWorld = (s.type === "geo" || s.type === "frame")
        ? { x: s.x, y: s.y } : world
      root._lastWorld = world
      root._touch()
    } else {
      root.host.cancelEdit()
      root._resetDrag()
    }
  }

  // Finish a text/note drag. A click still gets the old defaults (an
  // auto-sized text box at the pointer, or a centred 200px note); a drag gets
  // the area the pointer actually covered.
  function _finishCreatable(kind) {
    if (root.host === null || root.document() === null) return
    const m = root._marquee
    const dragged = m !== null
      && Math.hypot(m.x1 - m.x0, m.y1 - m.y0) >= 6
    let x = 0, y = 0, w = 0, h = 0
    if (dragged) {
      const a = root.worldAt(Math.min(m.x0, m.x1), Math.min(m.y0, m.y1))
      const b = root.worldAt(Math.max(m.x0, m.x1), Math.max(m.y0, m.y1))
      x = root._snap(a.x)
      y = root._snap(a.y)
      w = Math.max(kind === "note" ? 40 : 20, Math.abs(root._snap(b.x) - x))
      h = Math.max(kind === "note" ? 40 : 20, Math.abs(root._snap(b.y) - y))
    } else {
      const p = root.worldAt(m !== null ? m.x0 : root.width / 2,
        m !== null ? m.y0 : root.height / 2)
      if (kind === "text") {
        x = root._snap(p.x)
        y = root._snap(p.y)
      } else {
        x = root._snap(p.x) - 100
        y = root._snap(p.y) - 100
        w = 200
        h = 200
      }
    }
    root._mode = false
    root._modeName = ""
    root._marquee = null
    if (kind === "text") {
      // The spawn stays inside one open transaction until the inline editor
      // closes. A box that never receives text can then be cancelled whole,
      // leaving neither an empty object nor a no-op undo step behind. The
      // dragged rectangle is only a target: the box itself always hugs the
      // text, so no spawn can leave a large empty frame around a label.
      root.host.beginEdit("Text")
      const opts = {
        page: root.pageId, parent: root.pageId, x: x, y: y,
        text: "", autoSize: true
      }
      const s = Model.addShape(root.document(), "text", opts)
      root._applyDefaultStyle(s)
      root.host.select([s.id], false)
      root._freshTextId = s.id
      root._spawnPending = true
      root.host.editText(s.id)
    } else {
      const s = Model.addShape(root.document(), "note", {
        page: root.pageId, parent: root.pageId, x: x, y: y,
        w: w, h: h, text: ""
      })
      root._applyDefaultStyle(s)
      s.color = "yellow"
      root.host.select([s.id], false)
      root.host.beginEdit("Note")
      root.host.touch()
      root.host.commitEdit()
      root.host.editText(s.id)
    }
    // The one-shot text and note tools end here too, while the inline editor
    // is still open. finishTool only changes the armed tool; setTool would
    // commit the editor and lose the new box.
    root.host.finishTool()
    canvas.requestPaint()
  }

  function _startMove(world) {
    root._marquee = null
    root._mode = true
    root._modeName = "move"
    root._startWorld = world
    root._lastWorld = world
    root._startBounds = Model.selectionBounds(root.document(), root.selection)
    root._baseShapes = Model.clone(root.document().shapes)
    root._baseBindings = Model.clone(root.document().bindings)
    root._begin("Move")
  }

  function _eraseAt(world) {
    if (root.document() === null) return
    const hit = Model.hitTest(root.document(), root.pageId, world, Math.max(4, 10 / root.zoom))
    if (hit === null) return
    Model.removeShape(root.document(), hit)
    const selection = root.host.selection.filter(id => id !== hit)
    root.host.select(selection, false)
    root._touch()
  }

  // ---------------------------------------------------------------- move

  function move(x, y, modifiers) {
    if (!root._mode || root.host === null) return
    const world = root.worldAt(x, y)
    if (root._modeName === "pan") {
      if (Math.hypot(x - root._startScreen.x, y - root._startScreen.y) >= 3)
        root._panMoved = true
      root.host.setCamera(root._startCamera.x - (x - root._startScreen.x) / root.zoom,
        root._startCamera.y - (y - root._startScreen.y) / root.zoom, root.zoom)
      return
    }
    if (root._modeName === "move") {
      if (root.host.grid === true && root._startBounds !== null) {
        const step = Math.max(1, Number(root.document().gridSize) || 10)
        const dx = Math.round((root._startBounds.x + world.x - root._startWorld.x) / step) * step - root._startBounds.x
        const dy = Math.round((root._startBounds.y + world.y - root._startWorld.y) / step) * step - root._startBounds.y
        root._restoreBase()
        Model.translateShapes(root.document(), root.host.selection, dx, dy)
      } else {
        const dx = world.x - root._lastWorld.x
        const dy = world.y - root._lastWorld.y
        Model.translateShapes(root.document(), root.host.selection, dx, dy)
      }
      root._lastWorld = world
      root._touch()
      return
    }
    if (root._modeName === "resize") {
      root._resizeTo(world, modifiers)
      return
    }
    if (root._modeName === "rotate") {
      root._rotateTo(world, modifiers)
      return
    }
    if (root._modeName === "erase") {
      root._eraseAt(world)
      return
    }
    if (root._modeName === "create-text" || root._modeName === "create-note") {
      if (root._marquee !== null) {
        root._marquee.x1 = x
        root._marquee.y1 = y
      }
      canvas.requestPaint()
      return
    }
    if (root._modeName === "laser") {
      const p = { x: x, y: y, t: Date.now() }
      const next = root._laser.slice()
      next.push(p)
      if (next.length > 240) next.shift()
      root._laser = next
      canvas.requestPaint()
      return
    }
    if (root._modeName !== "create" || root._draft === null) return
    const s = root._draft
    if (s.type === "draw" || s.type === "highlight") {
      if ((modifiers & Qt.ShiftModifier) !== 0) {
        s.points = [{ x: root._startWorld.x, y: root._startWorld.y, p: 0.5 },
          { x: world.x, y: world.y, p: 0.5 }]
      } else {
        const last = s.points[s.points.length - 1]
        if (Math.hypot(world.x - last.x, world.y - last.y) >= 1.2 / root.zoom) {
          const points = s.points.slice()
          points.push({ x: world.x, y: world.y, p: 0.5 })
          s.points = points
        }
      }
      Model.updatePointsBounds(s)
    } else if (s.type === "arrow") {
      let ex = world.x, ey = world.y
      if ((modifiers & Qt.ShiftModifier) !== 0) {
        const dx = ex - root._startWorld.x, dy = ey - root._startWorld.y
        const a = Math.round(Math.atan2(dy, dx) / (Math.PI / 4)) * (Math.PI / 4)
        const len = Math.hypot(dx, dy)
        ex = root._startWorld.x + Math.cos(a) * len
        ey = root._startWorld.y + Math.sin(a) * len
      }
      s.end = { x: ex, y: ey }
      Model.updateArrowBounds(s)
    } else if (s.type === "line") {
      const points = s.linePoints.slice()
      points[1] = { id: points[1].id, index: 1, x: world.x, y: world.y }
      s.linePoints = points
      Model.updatePointsBounds(s)
    } else if (s.type === "geo" || s.type === "frame") {
      let w = root._snap(world.x) - root._startWorld.x
      let h = root._snap(world.y) - root._startWorld.y
      if ((modifiers & Qt.ShiftModifier) !== 0) {
        const m = Math.max(Math.abs(w), Math.abs(h))
        w = Math.sign(w || 1) * m
        h = Math.sign(h || 1) * m
      }
      s.x = Math.min(root._startWorld.x, root._startWorld.x + w)
      s.y = Math.min(root._startWorld.y, root._startWorld.y + h)
      s.w = Math.abs(w)
      s.h = Math.abs(h)
    }
    root._touch()
  }

  function _restoreBase() {
    if (root._baseShapes === null) return
    root.document().shapes = Model.clone(root._baseShapes)
    root.document().bindings = Model.clone(root._baseBindings)
  }

  // A multi-object resize (or a group resize) goes through the model's generic
  // box transform, which scales geometry but not glyphs. Text descendants get
  // the same font factor here, and every text box is then replaced by the
  // measured glyphs so it cannot keep the scaled rectangle's empty padding.
  function _scaleTextFonts(factor) {
    if (root.document() === null || root.host === null) return
    const doc = root.document()
    const ids = []
    const visit = function(id) {
      if (ids.indexOf(id) !== -1) return
      ids.push(id)
      const s = Model.shapeById(doc, id)
      if (s === null || (s.type !== "group" && s.type !== "frame")) return
      const kids = Model.descendants(doc, id)
      for (let i = 0; i < kids.length; i++) visit(kids[i])
    }
    for (let i = 0; i < root.host.selection.length; i++) visit(root.host.selection[i])
    for (let i = 0; i < ids.length; i++) {
      const s = Model.shapeById(doc, ids[i])
      if (s === null || s.type !== "text") continue
      const base = s.fontScale !== undefined ? Number(s.fontScale) : 1
      s.fontScale = Math.max(0.15, Math.min(20, base * factor))
      root.sizeText(s)
    }
  }

  function _selectionMinSize() {
    // Text is deliberately not floored here: its box is re-hugged to the
    // measured glyphs after every resize, so that measurement is its floor.
    let minW = 1, minH = 1
    for (let i = 0; i < root.selection.length; i++) {
      const ids = [root.selection[i]].concat(Model.descendants(root.document(), root.selection[i]))
      for (let j = 0; j < ids.length; j++) {
        const s = Model.shapeById(root.document(), ids[j])
        if (s === null) continue
        if (s.type === "note") { minW = Math.max(minW, 40); minH = Math.max(minH, 40) }
        else if (s.type === "frame") { minW = Math.max(minW, 40); minH = Math.max(minH, 30) }
        else if (s.type === "image") { minW = Math.max(minW, 24); minH = Math.max(minH, 24) }
        else if (s.type === "geo") { minW = Math.max(minW, 10); minH = Math.max(minH, 10) }
        else if (s.type === "line" || s.type === "arrow") { minW = Math.max(minW, 8); minH = Math.max(minH, 8) }
      }
    }
    return { w: minW, h: minH }
  }

  function _resizeTo(world, modifiers) {
    if (root._startBounds === null) return
    const b = root._startBounds
    const h = root._handle.id
    let left = b.x, top = b.y, right = b.x + b.w, bottom = b.y + b.h
    if (h.indexOf("w") !== -1) left = root._snap(world.x)
    if (h.indexOf("e") !== -1) right = root._snap(world.x)
    if (h.indexOf("n") !== -1) top = root._snap(world.y)
    if (h.indexOf("s") !== -1) bottom = root._snap(world.y)

    if (h === "n" || h === "s") { left = b.x; right = b.x + b.w }
    if (h === "e" || h === "w") { top = b.y; bottom = b.y + b.h }

    let w = right - left
    let hh = bottom - top
    if ((modifiers & Qt.ShiftModifier) !== 0 && b.w > 0 && b.h > 0) {
      const aspect = b.w / b.h
      if (Math.abs(w) / Math.max(1, Math.abs(hh)) > aspect) hh = Math.sign(hh || 1) * Math.abs(w) / aspect
      else w = Math.sign(w || 1) * Math.abs(hh) * aspect
      if (h.indexOf("w") !== -1) left = right - w
      if (h.indexOf("e") !== -1) right = left + w
      if (h.indexOf("n") !== -1) top = bottom - hh
      if (h.indexOf("s") !== -1) bottom = top + hh
    }
    const limits = root._selectionMinSize()
    const resizeX = h.indexOf("e") !== -1 || h.indexOf("w") !== -1
    const resizeY = h.indexOf("n") !== -1 || h.indexOf("s") !== -1
    // Enforce the selection's own floor only on the axes the handle actually
    // edits. Applying a vertical minimum while dragging a side handle would
    // inflate an intentionally flat line or frame.
    if (resizeX) {
      w = Math.sign(w || 1) * Math.max(limits.w, Math.abs(w))
      if (h.indexOf("w") !== -1) left = right - w
      else if (h.indexOf("e") !== -1) right = left + w
    } else if (Math.abs(w) < 2) {
      w = 2 * Math.sign(w || 1)
    }
    if (resizeY) {
      hh = Math.sign(hh || 1) * Math.max(limits.h, Math.abs(hh))
      if (h.indexOf("n") !== -1) top = bottom - hh
      else if (h.indexOf("s") !== -1) bottom = top + hh
    } else if (Math.abs(hh) < 2) {
      hh = 2 * Math.sign(hh || 1)
    }
    const anchor = {
      x: h.indexOf("w") !== -1 ? b.x + b.w : b.x,
      y: h.indexOf("n") !== -1 ? b.y + b.h : b.y
    }
    // Signed scale factors are the mirroring decision: dragging a west or
    // north handle past its opposite edge produces a negative factor and
    // flips the selection. Taking the absolute value here (and multiplying by
    // -1 for those handles below) mirrored every ordinary west/north resize
    // instead of only the ones that crossed the anchor.
    const sx = w / Math.max(0.001, b.w)
    const sy = hh / Math.max(0.001, b.h)
    root._restoreBase()
    // A text box is scaled as a text object, not as an empty rectangle: the
    // glyphs grow/shrink with the drag and the box re-hugs them, so it can
    // never end up smaller than the text it contains.
    if (root.selection.length === 1) {
      const text = Model.shapeById(root.document(), root.selection[0])
      if (text !== null && text.type === "text") {
        const axisX = h.indexOf("e") !== -1 || h.indexOf("w") !== -1
        const axisY = h.indexOf("n") !== -1 || h.indexOf("s") !== -1
        const factor = axisX && axisY
          ? Math.sqrt(Math.max(0.000001, Math.abs(sx) * Math.abs(sy)))
          : (axisX ? Math.abs(sx) : Math.abs(sy))
        const base = text.fontScale !== undefined ? Number(text.fontScale) : 1
        text.fontScale = Math.max(0.15, Math.min(20, base * factor))
        // Scale the glyphs, then replace the dragged rectangle with the box
        // those glyphs actually occupy. The opposite edge stays anchored, so
        // a west or north handle grows the text away from the edge the user
        // is holding still instead of leaving it at the old top-left corner.
        const metrics = root._textMetrics(text.text, text, Model.textFontSize(text))
        const tw = Math.max(8, metrics.width + 2)
        const th = Math.max(1, metrics.height)
        text.autoSize = true
        text.x = h.indexOf("w") !== -1 ? right - tw : Math.min(left, right)
        text.y = h.indexOf("n") !== -1 ? bottom - th : Math.min(top, bottom)
        text.w = tw
        text.h = th
        root._touch()
        return
      }
    }
    Model.scaleShapes(root.document(), root.host.selection, anchor, sx, sy)
    const axisX = h.indexOf("e") !== -1 || h.indexOf("w") !== -1
    const axisY = h.indexOf("n") !== -1 || h.indexOf("s") !== -1
    root._scaleTextFonts(axisX && axisY
      ? Math.sqrt(Math.max(0.000001, Math.abs(sx) * Math.abs(sy)))
      : (axisX ? Math.abs(sx) : Math.abs(sy)))
    root._touch()
  }

  function _rotateTo(world, modifiers) {
    if (root.selection.length !== 1) return
    const s = Model.shapeById(root.document(), root.selection[0])
    if (s === null || root._startBounds === null) return
    const c = { x: root._startBounds.x + root._startBounds.w / 2, y: root._startBounds.y + root._startBounds.h / 2 }
    let angle = Math.atan2(world.y - c.y, world.x - c.x)
    const start = Math.atan2(root._startWorld.y - c.y, root._startWorld.x - c.x)
    if ((modifiers & Qt.ShiftModifier) !== 0)
      angle = Math.round(angle / (Math.PI / 12)) * (Math.PI / 12)
    s.rotation = root._startRotation + (angle - start)
    root._touch()
  }

  // ---------------------------------------------------------------- release

  function release(x, y, modifiers) {
    if (root.host !== null && typeof root.host.endStroke === "function") root.host.endStroke()
    if (!root._mode || root.host === null) return
    const mode = root._modeName
    const world = root.worldAt(x, y)
    if (mode === "create-text" || mode === "create-note") {
      root._finishCreatable(mode === "create-text" ? "text" : "note")
      root._resetDrag()
      canvas.requestPaint()
      return
    }
    if (mode === "create" && root._draft !== null) {
      const s = root._draft
      if ((s.type === "draw" || s.type === "highlight") && s.points.length < 2) {
        Model.removeShape(root.document(), s.id)
        root._changed = false
      } else if (s.type === "arrow") {
        const startTarget = root._bindTargetAt(s.start, s.id)
        const endTarget = root._bindTargetAt(s.end, s.id)
        if (startTarget !== "") Model.bindArrow(root.document(), s.id, "start", startTarget, s.start)
        if (endTarget !== "") Model.bindArrow(root.document(), s.id, "end", endTarget, s.end)
        Model.updateArrowBounds(s)
        const length = Math.hypot(s.end.x - s.start.x, s.end.y - s.start.y)
        if (length < 8) {
          Model.removeShape(root.document(), s.id)
          root._changed = false
        } else root._changed = true
      } else if (s.type === "geo" || s.type === "frame") {
        const min = root._minCreateSize(s.type)
        const dragged = root._startWorld !== null
          && Math.hypot(world.x - root._startWorld.x, world.y - root._startWorld.y) >= 4
        if (!dragged) {
          if (s.type === "geo") { s.w = 100; s.h = 100; s.x = root._snap(world.x) - 50; s.y = root._snap(world.y) - 50 }
          else { s.w = 480; s.h = 300; s.x = root._snap(world.x) - 240; s.y = root._snap(world.y) - 150 }
        } else {
          s.w = Math.max(min.w, s.w)
          s.h = Math.max(min.h, s.h)
        }
        root._changed = true
      } else if (s.type === "line") {
        let length = 0
        for (let i = 1; i < s.linePoints.length; i++)
          length += Math.hypot(s.linePoints[i].x - s.linePoints[i - 1].x,
            s.linePoints[i].y - s.linePoints[i - 1].y)
        if (s.linePoints.length < 2 || length < 8) {
          Model.removeShape(root.document(), s.id)
          root._changed = false
        }
      }
      root._commit()
      // godraw's automatic box selection: a finished box, arrow or line is
      // selected at once and a one-shot creation tool returns to Select, so
      // the fresh object is ready to drag. Freehand ink is not a box: the
      // draw tool stays armed and a stroke gets no selection frame.
      if (Model.shapeById(root.document(), s.id) !== null
          && s.type !== "draw" && s.type !== "highlight") {
        root.host.select([s.id], false)
        root.host.finishTool()
      }
    } else if (mode === "erase") {
      root._commit()
    } else if (mode === "move" || mode === "resize" || mode === "rotate") {
      root._commit()
    } else if (mode === "pan") {
      // A click that never moved is still the old empty-canvas deselect; a
      // drag is a pan and leaves the selection where it was.
      if (root._panSelect && !root._panMoved
          && (modifiers & Qt.ShiftModifier) === 0) root.host.select([], false)
    } else if (mode === "laser") {
      laserTimer.running = root._laser.length > 1
    }
    root._resetDrag()
    canvas.requestPaint()
  }

  function cancelGesture() {
    if (!root._mode) return
    root._resetDrag()
    if (root.host !== null) {
      root.host.cancelEdit()
      root.host.endStroke()
    }
    canvas.requestPaint()
  }

  function doubleClick(x, y) {
    if (root.host === null) return
    const world = root.worldAt(x, y)
    const hit = Model.hitTest(root.document(), root.pageId, world, Math.max(4, 8 / root.zoom))
    if (hit === null) return
    const s = Model.shapeById(root.document(), hit)
    if (s === null) return
    root.host.select([hit], false)
    if (s.type === "line") {
      root.host.beginEdit("Add point")
      const points = s.linePoints.slice()
      let best = 0, bestDist = Infinity
      for (let i = 1; i < points.length; i++) {
        const d = Model.distanceToSegment(world.x, world.y, points[i - 1].x, points[i - 1].y, points[i].x, points[i].y)
        if (d < bestDist) { bestDist = d; best = i }
      }
      points.splice(best, 0, { id: "p" + (points.length + 1), index: best, x: world.x, y: world.y })
      for (let i = 0; i < points.length; i++) points[i].index = i
      s.linePoints = points
      Model.updatePointsBounds(s)
      root.host.touch()
      root.host.commitEdit()
      canvas.requestPaint()
      return
    }
    if (s.type === "text" || s.type === "note" || s.type === "geo" || s.type === "arrow" || s.type === "frame")
      root.host.editText(hit)
  }

  // ---------------------------------------------------------------- text

  function beginTextEdit(id) {
    if (root.document() === null) return false
    if (root.textEditing) root.commitEditor()
    const s = Model.shapeById(root.document(), id)
    if (s === null) {
      root._freshTextId = ""
      root._spawnPending = false
      root._editorFresh = false
      return false
    }
    root._editorFresh = root._freshTextId === String(id)
    root._freshTextId = ""
    root._spawnPending = false
    root.host.beginEdit("Edit text")
    root.editingId = id
    root._editorLoading = true
    root._editorClosing = false
    const text = s.type === "frame" ? (s.name || "") : (s.text || "")
    editor.text = text
    editor.selectAll()
    const generation = ++root._editorGeneration
    root.textEditing = true
    root.editingChanged(true)
    Qt.callLater(function() {
      if (!root.textEditing || generation !== root._editorGeneration) return
      editor.forceActiveFocus()
      editor.selectAll()
      root._editorLoading = false
    })
    return true
  }

  function _syncEditorToShape() {
    if (!root.textEditing || root.document() === null) return
    const s = Model.shapeById(root.document(), root.editingId)
    if (s === null) return
    if (s.type === "frame") s.name = editor.text
    else s.text = editor.text
    root.host.touch()
    canvas.requestPaint()
  }

  function _editorTextChanged() {
    if (!root.textEditing || root._editorLoading || root.document() === null) return
    root._syncEditorToShape()
  }

  // The editor edits the Markdown-shaped source directly, so the shell's
  // native selection semantics still apply. With no selection a pair of
  // markers is inserted and the caret lands between them; with a selection
  // the selected lines are wrapped or unwrapped as one operation.
  function applyRichStyle(name) {
    if (!root.textEditing) return false
    const token = name === "bold" ? "**" : name === "italic" ? "*" : "__"
    const start = editor.selectionStart
    const end = editor.selectionEnd
    const text = editor.text
    if (end <= start) {
      const at = editor.cursorPosition
      editor.text = text.slice(0, at) + token + token + text.slice(at)
      editor.cursorPosition = at + token.length
      root._syncEditorToShape()
      return true
    }
    const selected = text.slice(start, end)
    const replaced = Model.toggleRichMark(selected, token)
    editor.text = text.slice(0, start) + replaced + text.slice(end)
    editor.cursorPosition = start + replaced.length
    root._syncEditorToShape()
    return true
  }

  function _textMetrics(text, s, size) {
    const ctx = canvas.getContext("2d")
    if (ctx === null) return { width: s.w, height: s.h }
    // A gesture can ask for a measurement while the context still holds the
    // previous frame's world transform; measureText follows that transform in
    // Qt's canvas, so measure in an untransformed space.
    ctx.save()
    ctx.setTransform(1, 0, 0, 1, 0, 0)
    // Use the same quoted stack as paintText: a bare "Patrick Hand" is not a
    // valid canvas font and would measure every glyph at the 10px default.
    const m = Model.measureRichText(ctx, text, size, Model.fontStack(s.font, root.drawFamily))
    ctx.restore()
    return m
  }

  function sizeText(shape) {
    if (!canvas.available) {
      Model.autoSizeText(shape)
      return
    }
    const metrics = root._textMetrics(shape.text, shape, Model.textFontSize(shape))
    shape.w = Math.max(8, metrics.width + 2)
    shape.h = Math.max(1, metrics.height)
    shape.autoSize = true
  }

  function _measureEditor(s) {
    const isText = s.type === "text"
    const size = isText ? Model.textFontSize(s) : Theme.labelSize(s.size)
    const m = root._textMetrics(editor.text, s, size)
    return { w: m.width + 2, h: Math.max(size, m.height) }
  }

  function commitEditor() {
    if (!root.textEditing || root._editorClosing) return
    root._editorClosing = true
    const s = root.document() !== null ? Model.shapeById(root.document(), root.editingId) : null
    const blank = s !== null && s.type === "text" && String(editor.text).trim() === ""
    if (s !== null) {
      if (blank && root._editorFresh) {
        // Nothing was typed into a freshly spawned box: roll the whole spawn
        // back instead of leaving an invisible object with its own undo step.
        root.host.cancelEdit()
      } else if (blank) {
        Model.removeShape(root.document(), s.id)
        root.host.select([], false)
        root.host.touch()
        root.host.commitEdit()
      } else {
        if (s.type === "frame") s.name = editor.text
        else s.text = editor.text
        if (s.type === "text") root.sizeText(s)
        root.host.touch()
        root.host.commitEdit()
      }
    } else if (root.host !== null) root.host.cancelEdit()
    root._finishEditor()
  }

  function cancelEditor() {
    if (!root.textEditing) return
    root._editorClosing = true
    if (root.host !== null) root.host.cancelEdit()
    root._finishEditor()
  }

  function _finishEditor() {
    root.textEditing = false
    root.editingId = ""
    root._editorFresh = false
    root._spawnPending = false
    root._editorClosing = false
    root.editingChanged(false)
    canvas.requestPaint()
  }

  Rectangle {
    id: editorFrame
    objectName: "canvasTextEditorFrame"

    readonly property var shape: root._editorShape
    readonly property var metrics: shape?.type === "text" ? root._measureEditor(shape) : null
    readonly property point screenPoint: shape === null ? Qt.point(0, 0)
      : Qt.point(root.width / 2 + (shape.x - root.camX) * root.zoom,
                 root.height / 2 + (shape.y - root.camY) * root.zoom)
    readonly property var swatch: Theme.swatch(Theme.palette(root.dark), shape?.color)
    readonly property real popupTop: shape === null || !root._editorPopup ? 0
      : screenPoint.y - Model.frameTitleMetrics(shape).top * root.zoom - height - 8

    visible: root.textEditing && shape !== null
    z: 200
    x: root._editorPopup ? Math.max(0, Math.min(screenPoint.x, root.width - width)) : screenPoint.x
    y: !root._editorPopup ? screenPoint.y : popupTop >= 8 ? popupTop
      : Math.max(8, Math.min(root.height - height - 8, screenPoint.y + 8))
    width: root._editorPopup ? Math.min(260, Math.max(160, root.width - 16))
      : Math.max(24 * root.zoom, Math.max(20, metrics?.w ?? shape?.w ?? 0) * root.zoom + 4)
    height: root._editorPopup ? 34
      : Math.max(20 * root.zoom, (metrics?.h ?? shape?.h ?? 0) * root.zoom + 4)
    color: shape?.type === "note" ? swatch.noteFill : (root.dark ? "#17171a" : "#ffffff")
    border.width: 1
    border.color: Ui.solid("accent")
    radius: RoundingPolicy.radius

    TextEdit {
      id: editor
      objectName: "canvasTextEditor"

      anchors.fill: parent
      anchors.margins: root._editorPopup ? 8 : 2
      textFormat: TextEdit.PlainText
      wrapMode: root._editorNoWrap ? TextEdit.NoWrap : TextEdit.Wrap
      selectByMouse: true
      activeFocusOnPress: true
      color: root._editorPopup ? Ui.solid("foreground_0")
        : editorFrame.shape?.type === "note" ? editorFrame.swatch.noteText : editorFrame.swatch.solid
      font.pixelSize: root._editorPopup ? 14 : Math.max(1, root._editorFontSize * root.zoom)
      font.family: root._editorPopup ? "sans-serif" : Theme.fontFamily(editorFrame.shape?.font, root.drawFamily)
      selectionColor: Ui.tint("accent", 0.35)

      onTextChanged: root._editorTextChanged()
      onActiveFocusChanged: {
        if (!activeFocus && visible && !root._editorClosing) root.commitEditor()
      }
      Keys.onPressed: event => {
        if (event.key === Qt.Key_Escape) {
          root.commitEditor()
          event.accepted = true
        } else if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter)
            && (event.modifiers & Qt.ShiftModifier) === 0) {
          root.commitEditor()
          event.accepted = true
        }
      }
    }
  }
}
