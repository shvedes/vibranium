pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type signal-handler-parameters
import QtQuick
import QtQuick.Effects
import Quickshell.Wayland
import qs.common
import "../../../../common/capture/ShotLib.js" as ShotLib
import "../../../../common/math/Color.js" as Color
import "../../../../common/math/Range.js" as Range
import "PreviewPlacement.js" as PreviewPlacement

// Full-screen still frame of one screen for the native color pick: the
// captured frame renders through ScreencopyView (same backend as the
// lockscreen), a click surface samples the position, right click or Esc
// cancels. The magnifier is the cursor: a circular lens centered on the
// pointer (the real cursor is blanked) shows literal pixels - the frame
// itself, scaled up about the pointer and cropped to the lens, one
// magScale block per source pixel - and a cross marks the exact pixel
// the click samples. Near screen
// edges the circle flattens into a rectangle that fits the remaining
// space (always animated), and the magnified view is clamped inside the
// frame: the aimed pixel then travels magScale screen pixels per pointer
// pixel, which no mouse can aim finely, so the arrow keys step the cross by
// whole frame pixels; a non-directional drop shadow follows the shape. The
// module grabs captureItem and reads the pixel in-process.
//
// The lens is an Image, not a Canvas, and that is load-bearing twice over.
// Qt's Context2D has no imageSmoothingEnabled state - the assignment is
// accepted and ignored, and the painter's transform hint behind it is not
// reachable from QML - so a Canvas drawImage always interpolates and the lens
// would show a blend of up to four frame pixels where the cross sits, a
// color no probe ever copies. And drawImage on an Image argument does not
// use the item's texture either: it resolves to a pixmap Qt loads itself,
// asynchronously, from the source URL, so every paint before that load lands
// draws nothing and the lens is a black box until the pointer happens to move
// again. An Image with smooth: false sidesteps both: it samples the texture
// nearest, and it loads the URL the ordinary way.
//
LayerSurface {
  id: overlay

  signal pickedAt(real x, real y)
  signal sampled(real r, real g, real b, real a, int gen)
  signal sampleFailed()

  // The module's generation check. The sampler lives under THIS window so it
  // always has a scene graph, including when the session is standalone and
  // the bar module is absent.
  property var pickValid: null
  // The pick is being abandoned: Escape and right-click today, and the module
  // abandons on its own for a screen that went away or a bar that was disabled.
  signal cancelled()

  // The aimed point in window coordinates: the magnifier is centered on it
  // and a pick samples it. Pointer motion re-aims it at the pointer, and the
  // arrow keys step it off the pointer by whole frame pixels.
  property real aimX: -1
  property real aimY: -1

  // Optional floating readout of the aimed pixel in the island's active
  // format. The module captures that format when the pick starts; the overlay
  // formats each live sample with it.
  property string format: "hex"
  property bool previewEnabled: false
  property string previewCode: ""

  // Magnifier scale in integer steps (source px -> lens px). Every step
  // draws a hard-edged block per source pixel on the Canvas.
  property int magScale: 10

  // The window's own effective device pixel ratio: the ratio Qt rasterizes
  // the lens backing and a grabToImage target at, read off the window that
  // owns them, so a pick on one output never carries another output's ratio
  // into the arithmetic. Screen.devicePixelRatio is a different number
  // whenever Qt's ratio is already folded into the window's logical size
  // (this window is 1600x900 over a 1920x1080 frame: 2 there, 1.2 here),
  // so it is only the fallback for a window that has no ratio of its own.
  readonly property real dpr: devicePixelRatio > 0
    ? devicePixelRatio
    : ShotLib.qtDpr(Screen.devicePixelRatio)

  // The grabbed frame the lens magnifies, empty between picks.
  property string frameUrl: ""

  // Frame pixels per window-logical pixel, measured off the frame the capture
  // delivered. This is the ratio the lens magnifies by and the ratio the
  // module's probe has to read a click's pixel with, so it is one number for
  // both: a probe that maps the same click through a second ratio returns a
  // real color from the wrong place.
  readonly property real frameRatio: view.sourceSize.width > 0 && view.width > 0
    ? view.sourceSize.width / Math.max(1, view.width)
    : 0

  // The rendered frame view; the module grabs this for the pixel read.
  property alias captureItem: view
  readonly property bool frameReady: view.hasContent

  // Step the aim by whole frame pixels. The landing point is the CENTRE of
  // the target pixel: the module's probe floors a window coordinate into a
  // frame pixel, so a centre is the one place a step can neither round into a
  // neighbour nor leave the cross sitting on a block boundary.
  function nudgeAim(dx, dy) {
    const fw = view.sourceSize.width
    const fh = view.sourceSize.height
    const r = overlay.frameRatio
    if (fw <= 0 || fh <= 0 || !(r > 0)) return false
    const px = Math.floor(overlay.aimX * r)
    const py = Math.floor(overlay.aimY * r)
    const nx = Range.clamp(px + dx, 0, fw - 1)
    const ny = Range.clamp(py + dy, 0, fh - 1)
    if (nx === px && ny === py) return false
    overlay.aimX = (nx + 0.5) / r
    overlay.aimY = (ny + 0.5) / r
    return true
  }

  // Commit the aimed pixel. A click and the confirm key both come through
  // here, so the cross and what a pick samples can never name different
  // pixels. An aim outside this surface has no pixel to sample: the exclusive
  // surface keeps the pointer even when the cursor sits on another output, and
  // the module's probe clamps an out-of-frame coordinate to the frame's edge -
  // a real color from the wrong place.
  function pickCurrent(gen) {
    return typeof overlay.pickValid === "function" ? overlay.pickValid(gen) : false
  }

  function sample(url, x, y, ratio, gen) {
    sampler.pending = { gen: gen, url: url, x: x, y: y, ratio: ratio }
    samplerProbe.source = url
    sampler.loadImage(url)
  }

  function retireSampler() {
    sampler.pending = null
    samplerProbe.source = ""
  }

  function pickAim() {
    if (overlay.aimX < 0 || overlay.aimY < 0) return false
    if (overlay.aimX > overlay.width) return false
    if (overlay.aimY > overlay.height) return false
    overlay.pickedAt(overlay.aimX, overlay.aimY)
    return true
  }

  // Wall clock of the map that started the capture cycle, 0 while the
  // overlay is closed. The frame's arrival is the one piece of timing a
  // user feels as lag in this component (the overlay is up and blank until
  // it lands), so the capture line carries it.
  surface: "vibranium:color-pick"
  // Exclusive, never OnDemand: the pick is a modal surface that owns the
  // screen for as long as it is up, and an OnDemand surface only takes the
  // keyboard when the compositor hands it over. Another overlay that already
  // holds the input - an open menu, the tray menu, an island with its focus
  // grab - keeps it, and the pick then sees no pointer at all: the lens stops
  // following the cursor and the right click that should cancel never
  // arrives. Exclusive is what every other full-screen pick surface in the
  // shell asks for (the capture picker, the Media Player's edit surface, the
  // QR overlay), and it is released on close with the surface.
  WlrLayershell.keyboardFocus: overlay.visible ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

  // One still frame of the source screen. Captures only ever run while
  // the overlay is mapped: at boot the capture backend has no recording
  // context yet and every premature request just warns.
  ScreencopyView {
    id: view

    anchors.fill: parent
    captureSource: overlay.visible ? overlay.screen : null
    live: false
    paintCursor: false
    visible: true
    // Rendered from the first frame, shown only once a frame exists:
    // grabToImage() reads the scene graph, and an item the scene graph
    // never rendered (visible: false) hands back a near-empty node - the
    // "smaller than needed, pinned top left, black borders on the
    // right/bottom" result, which is a broken grab and not a scaled one.
    // Opacity carries the show/hide so the node exists for the grab below.
    opacity: hasContent ? 1 : 0
    onStopped: {
      // The compositor ended the stream without a frame: that is the real
      // readiness edge, so every later request rides it and nothing here
      // guesses a delay. visible is the liveness gate - closing the overlay
      // stops the chain - and a stop after a good capture cannot loop.
      if (overlay.visible && !view.hasContent) view.captureFrame()
    }
    onHasContentChanged: {
      // Frame landed: decode it once for the lens Canvas. The grab is
      // stable - the view is live:false, nothing moves under the lens.
      if (!hasContent) return
      // The target is explicit, derived from the frame that actually landed
      // and this window's own ratio, so the size the lens maps through comes
      // from the frame instead of from the item. Qt's implicit "grab at item
      // size" default rounds the item size independently of the surface it
      // backs, which is how a 1920x1080 frame comes back a few percent short
      // of itself. Qt still rounds the file it writes, so the result can sit
      // a device pixel off the frame (1921x1080 at a window ratio of 1.32);
      // the lens absorbs that, because it derives its own ratio from the file
      // it draws rather than assuming the frame's size.
      // ShotLib.grabTargetSize is the shared form of that arithmetic.
      const frame = ShotLib.grabSourceSize(view.width, view.height, overlay.dpr,
        view.sourceSize.width, view.sourceSize.height)
      const target = ShotLib.grabTargetSize(frame.width, frame.height, overlay.dpr)
      view.grabToImage(r => {
        const url = r && r.url !== undefined ? String(r.url) : ""
        // The lens has no frame to magnify. The pick itself is unaffected -
        // the module grabs its own.
        if (url === "") return
        overlay.frameUrl = url
      }, Qt.size(target.width, target.height))
    }
  }

  // Arm on map, reset the cursor so the magnifier only appears after the
  // first real move of this pick, and start the capture cycle with one
  // deferred request. The 120 ms grace is a real compositor constraint: on
  // the map event the layer surface is not committed yet and captureFrame is
  // refused with "no recording context". Every later request rides
  // view.onStopped - the compositor's own end-of-stream edge - rather than a
  // timer guessing readiness.
  onVisibleChanged: {
    overlay.aimX = -1
    overlay.aimY = -1
    overlay.frameUrl = ""
    if (visible) capTimer.restart()
    else capTimer.stop()
  }

  Timer {
    id: capTimer

    // One-shot compositor grace, one captureFrame per pick. No retry ladder
    // and no secondary interval: a frame that never lands is reported by
    // view.onStopped, which is where the next request belongs.
    interval: 120
    repeat: false
    running: false
    onTriggered: {
      if (!overlay.visible || view.hasContent) return
      view.captureFrame()
    }
  }

  // The lens is the cursor: centered on the pointer (the real cursor is
  // blanked while the lens is up). Away from edges it is a circle; near
  // an edge it flattens into a rectangle that fills the space up to the
  // edge, animated through its corner radius. The magnified frame is
  // clipped by a MultiEffect layer mask; nothing else draws on top. The
  // magnifier never takes buttons so clicks fall through
  // to the sampling surface.
  Item {
    id: magnifier

    readonly property bool shown: view.hasContent && overlay.aimX >= 0
    readonly property real size: 150
    readonly property real half: size / 2
    // Logical pixels per frame pixel: what magScale asks for, expressed in
    // the frame's own grid. The magnified Image below is scaled by exactly
    // this, which is what puts one frame pixel under magScale logical pixels.
    readonly property real magStep: overlay.frameRatio > 0
      ? overlay.magScale / overlay.frameRatio
      : 1
    // Aimed point in box-local coordinates. It drives the shape only: the
    // cross below is read back off the magnified view's own transform.
    readonly property real lensX: overlay.aimX - x
    readonly property real lensY: overlay.aimY - y
    // Corner radius fraction 1..0: 1 = circle, 0 = sharp rectangle.
    // Driven by the aim's distance to the nearest box edge, so the
    // lens flattens exactly as far as the screen forces it to. This one
    // is instant and functional: the mask and the shadow shape must match
    // the current box, never a lagging value.
    readonly property real rf: {
      const room = Math.min(lensX, width - lensX, lensY, height - lensY)
      return Range.clamp01(room / half)
    }
    // Visual radius fraction: rf smoothed for the mask and shadow shape
    // only. Functional math never reads this - a radius that lags the box
    // lets the cross ride outside it and snap back when the animation
    // reaches it ("jumps and pins to an edge"). This is the shape's
    // response to pointer motion, not a state change, so the gate below
    // drops the easing only: the value still lands in the tick it starts.
    property real rfVis: rf

    Behavior on rfVis {
      enabled: MotionPolicy.enabled
      NumberAnimation {
        duration: Ui.fastMs
        easing.type: Easing.OutCubic
      }
    }

    // Box around the aimed point: full circle extent where the screen
    // allows it, flush against each edge otherwise.
    x: overlay.aimX - Math.min(half, overlay.aimX)
    y: overlay.aimY - Math.min(half, overlay.aimY)
    width: Math.min(half, overlay.aimX)
      + Math.min(half, overlay.width - overlay.aimX)
    height: Math.min(half, overlay.aimY)
      + Math.min(half, overlay.height - overlay.aimY)
    visible: shown

    // Where the magnified view sits: the aim's frame pixel at the box
    // centre, then kept inside the frame, so a box flush against a screen
    // edge never magnifies past the frame's border. Two named values because
    // the cross reads the same numbers back rather than repeating them.
    readonly property real lensViewX: Range.clamp(
      width / 2 - overlay.aimX * magStep, width - overlay.width * magStep, 0)
    readonly property real lensViewY: Range.clamp(
      height / 2 - overlay.aimY * magStep, height - overlay.height * magStep, 0)
    // The cross marks the pixel a click samples: exactly where that magnified
    // view renders the aimed point, inset by 7px so the 13px bars stay inside
    // the shape. Reading the position off the view's own transform is the whole
    // point - a cross placed by its own separate formula is how the marked
    // pixel and the sampled one drift apart. Where the view was shifted to
    // stay inside the frame the cross follows it, so near a screen edge it
    // marks the sampled pixel rather than sitting under the pointer.
    readonly property real crossX: Math.max(7,
      Math.min(width - 7, lensViewX + overlay.aimX * magStep))
    readonly property real crossY: Math.max(7,
      Math.min(height - 7, lensViewY + overlay.aimY * magStep))
    // Read off the frame pixel the cross marks, so the mark keeps its contrast
    // as the lens moves over light and dark content. White until the first read.
    property string crossColor: "#ffffff"

    // Drop shadow under the lens, painted before lensClip so the lens
    // covers it. Its source is a dedicated hidden rounded rectangle -
    // NOT lensClip: that item's layer texture is the pre-mask content,
    // so shadowing it cast a big square slab past the shape. A plain
    // shape keeps the shadow glued to the circle-rectangle morph.
    Rectangle {
      id: shadowShape

      anchors.fill: parent
      radius: Math.min(magnifier.rfVis * Math.min(width, height) / 2,
        Math.min(width, height) / 2)
      visible: false
      color: "#000000"
    }

    MultiEffect {
      anchors.fill: shadowShape
      source: shadowShape
      shadowEnabled: true
      shadowBlur: 1.0
      shadowColor: "#b3000000"
    }

    // Masked clip: the magnified frame is cropped to the box and the
    // MultiEffect mask keeps only the disc of it.
    Item {
      id: lensClip

      anchors.fill: parent
      clip: true
      layer.enabled: true
      layer.smooth: true
      layer.samples: 4
      layer.effect: MultiEffect {
        maskEnabled: true
        maskSource: lensMask
        maskThresholdMin: 0.5
        // Max spread for softest rim: 0.05 was jagged, 0.3 moderate,
        // 0.85 ~1.3px, 1.0 ~1.8px logical feather while 0.5 keeps the
        // radius at 75px logical. Full 1.0 is the MultiEffect max.
        maskSpreadAtMin: 1.0
      }

      // The magnified frame, as an Image scaled about the pointer and
      // cropped by the box. An Image is the only magnifier this component can
      // use: Qt's Context2D has no imageSmoothingEnabled state at all - the
      // assignment is accepted and ignored, and the painter's transform hint
      // is not reachable from QML - so a Canvas drawImage always interpolates.
      // A Canvas lens therefore shows a blend of up to four frame pixels where
      // the cross sits, a color no probe ever copies, while smooth: false
      // keeps every block hard-edged at any ratio.
      //
      // The Image carries the whole mapping: at window size it is one frame
      // pixel per 1/frameRatio logical pixels, scaled by magStep, with the
      // pointer's frame pixel put at the box centre. The cross is read back
      // off that transform (magnifier.crossX), so what it marks and what a
      // click samples are the same number by construction.
      Image {
        id: lens

        width: overlay.width
        height: overlay.height
        transformOrigin: Item.TopLeft
        scale: magnifier.magStep
        x: magnifier.lensViewX
        y: magnifier.lensViewY
        source: overlay.frameUrl
        fillMode: Image.Stretch
        smooth: false
        cache: false
      }
    }

    // Mask shape for the rounded clip; only its layer texture is read.
    // Radius from the smoothed rfVis, capped to the geometry so a
    // mid-animation value can never exceed the box.
    Rectangle {
      id: lensMask

      anchors.fill: parent
      radius: Math.min(magnifier.rfVis * Math.min(width, height) / 2,
        Math.min(width, height) / 2)
      visible: false
      layer.enabled: true
      layer.smooth: true
      layer.samples: 4
    }

    // Cross over the sampled pixel (at crossX/crossY in lens coords). Its
    // color comes from the pixel underneath, so the mark stays visible on
    // any background. Zero-size anchor item so the bars center on the
    // point, wherever rim clamping pushed it.
    Item {
      x: magnifier.crossX
      y: magnifier.crossY

      Rectangle {
        anchors.centerIn: parent
        width: 1
        height: 13
        color: magnifier.crossColor
      }
      Rectangle {
        anchors.centerIn: parent
        width: 13
        height: 1
        color: magnifier.crossColor
      }
    }
  }

  // Live contrast for the cross. The mark covers one magnified source pixel -
  // the one a click samples - so its color is decided from that pixel in the
  // frame the lens shows. The hidden Image decodes the grabbed frame once per
  // pick; only the 1x1 Canvas repaints as the aim moves.
  Image {
    id: crossProbe

    visible: false
    cache: false
    source: overlay.frameUrl

    onStatusChanged: {
      if (status === Image.Ready && source !== "") crossSampler.loadImage(source)
    }
  }

  Canvas {
    id: crossSampler

    width: 1
    height: 1
    visible: false
    contextType: "2d"

    Connections {
      target: overlay

      function onAimXChanged() { crossSampler.requestPaint() }
      function onAimYChanged() { crossSampler.requestPaint() }
    }

    onImageLoaded: crossSampler.requestPaint()

    onPaint: {
      const url = crossProbe.source
      if (url === "" || crossProbe.status !== Image.Ready) return
      // The Canvas keeps its own copy of the frame; drawing before that copy
      // lands reads the bare backing - zeros - and colors the cross for black
      // over a pixel that was never black.
      if (!crossSampler.isImageLoaded(url)) return
      if (overlay.aimX < 0 || overlay.aimY < 0 || !(overlay.frameRatio > 0)) return
      const fw = crossProbe.implicitWidth
      const fh = crossProbe.implicitHeight
      if (fw <= 0 || fh <= 0) return
      const ctx = crossSampler.getContext("2d")
      if (ctx === null) return
      // The same floor-to-frame-pixel mapping the module's pick uses, so the
      // color read here belongs to the block the cross actually covers.
      const gx = Range.clamp(Math.floor(overlay.aimX * overlay.frameRatio), 0, fw - 1)
      const gy = Range.clamp(Math.floor(overlay.aimY * overlay.frameRatio), 0, fh - 1)
      ctx.clearRect(0, 0, 1, 1)
      ctx.drawImage(crossProbe, gx, gy, 1, 1, 0, 0, 1, 1)
      const px = ctx.getImageData(0, 0, 1, 1)
      if (!px || !px.data || px.data.length < 3) return
      const c = { r: px.data[0] / 255, g: px.data[1] / 255, b: px.data[2] / 255 }
      magnifier.crossColor = Color.contrastText(c)
      const code = Color.format(c, overlay.format, 1)
      overlay.previewCode = code === null ? "" : code
    }
  }

  // Floating code readout. It rides the magnifier box and jumps to whichever
  // side still has room when the lens flattens against a screen edge.
  Item {
    id: codeCard

    readonly property int pad: 8
    readonly property int cardHeight: 26
    readonly property int cardWidth: Math.ceil(codeText.implicitWidth) + 2 * pad

    z: 2
    visible: overlay.previewEnabled && magnifier.shown && overlay.previewCode !== ""
    // Two scalar calls on the pointer path: no box/card/screen literals and
    // no answer object per pointer sample. Placement.js decides the side
    // from the same nine scalars on both axes.
    x: PreviewPlacement.placeX(magnifier.x, magnifier.y, magnifier.width,
      magnifier.height, cardWidth, cardHeight, overlay.width, overlay.height, 10)
    y: PreviewPlacement.placeY(magnifier.x, magnifier.y, magnifier.width,
      magnifier.height, cardWidth, cardHeight, overlay.width, overlay.height, 10)
    width: cardWidth
    height: cardHeight

    Rectangle {
      anchors.fill: parent
      radius: RoundingPolicy.radius
      color: Ui.solid("background_1")
      border.width: 1
      border.color: Ui.solid("accent")
    }

    Text {
      id: codeText

      anchors.centerIn: parent
      text: overlay.previewCode
      color: Ui.solid("foreground_0")
      font.pixelSize: Ui.fontS
      font.family: Ui.fontFamily
      textFormat: Text.PlainText
    }
  }

  FocusScope {
    anchors.fill: parent
    focus: overlay.visible

    Keys.onEscapePressed: event => {
      overlay.cancelled()
      event.accepted = true
    }
    // Fine aim, one frame pixel per press, and the confirm key picks the
    // aimed pixel. The exclusive surface holds the keyboard for the whole
    // pick, so these cannot leak into another surface.
    Keys.onPressed: event => {
      if (event.key === Qt.Key_Left) overlay.nudgeAim(-1, 0)
      else if (event.key === Qt.Key_Right) overlay.nudgeAim(1, 0)
      else if (event.key === Qt.Key_Up) overlay.nudgeAim(0, -1)
      else if (event.key === Qt.Key_Down) overlay.nudgeAim(0, 1)
      else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter)
        overlay.pickAim()
      else return
      event.accepted = true
    }
  }

  MouseArea {

    anchors.fill: parent
    // Both buttons explicitly: the default is left-only, which silently
    // swallowed right clicks instead of cancelling.
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    hoverEnabled: true
    // The lens replaces the cursor while it is up; a cross cursor covers
    // the gap before the frame (or the first move) lands.
    cursorShape: magnifier.shown ? Qt.BlankCursor : Qt.CrossCursor
    onClicked: mouse => {
      // Left picks; right cancels like Esc.
      if (mouse.button === Qt.RightButton) {
        overlay.cancelled()
        return
      }
      // The aimed point, not the press point: an arrow-key step moves the
      // cross off the pointer, and the cross is what a pick samples. A fresh
      // overlay has no aim at all, so the first click establishes one; without
      // this a click on an untouched surface is silently discarded.
      if (overlay.aimX < 0 || overlay.aimY < 0) {
        overlay.aimX = mouse.x
        overlay.aimY = mouse.y
      }
      overlay.pickAim()
    }
    onPositionChanged: mouse => {
      // A moved pointer re-aims at itself, so a keyboard step holds only
      // until the pointer speaks again.
      overlay.aimX = mouse.x
      overlay.aimY = mouse.y
    }
    onWheel: wheel => {
      // One notch per 120 delta; integer scale keeps pixels crisp.
      overlay.magScale = Range.clamp(
        overlay.magScale + (wheel.angleDelta.y > 0 ? 1 : -1), 2, 20)
      wheel.accepted = true
    }
  }

  // The pixel readout lives under this window. A standalone session has no
  // BarView to host a Canvas; without this window's scene graph the sample
  // never paints and a click cannot confirm the pick.
  Image {
    id: samplerProbe
    visible: false
    cache: false
    source: ""
    onStatusChanged: {
      if (status !== Image.Ready || sampler.pending === null) return
      if (!overlay.pickCurrent(sampler.pending.gen)) return
      sampler.requestPaint()
    }
  }

  Canvas {
    id: sampler
    width: 1
    height: 1
    visible: false
    contextType: "2d"
    property var pending: null

    function finishFailed() {
      sampler.pending = null
      samplerProbe.source = ""
      overlay.sampleFailed()
    }

    onImageLoaded: sampler.requestPaint()
    onPaint: {
      if (sampler.pending === null || samplerProbe.status !== Image.Ready) return
      const p = sampler.pending
      if (!sampler.isImageLoaded(p.url)) {
        if (sampler.isImageError(p.url)) sampler.finishFailed()
        return
      }
      if (!overlay.pickCurrent(p.gen)) return
      const ctx = sampler.getContext("2d")
      if (ctx === null) {
        sampler.finishFailed()
        return
      }
      const fw = samplerProbe.implicitWidth
      const fh = samplerProbe.implicitHeight
      if (fw <= 0 || fh <= 0 || !(p.ratio > 0)) {
        sampler.finishFailed()
        return
      }
      const gx = Range.clamp(Math.floor(p.x * p.ratio), 0, fw - 1)
      const gy = Range.clamp(Math.floor(p.y * p.ratio), 0, fh - 1)
      ctx.clearRect(0, 0, 1, 1)
      ctx.drawImage(samplerProbe, gx, gy, 1, 1, 0, 0, 1, 1)
      const px = ctx.getImageData(0, 0, 1, 1)
      sampler.pending = null
      samplerProbe.source = ""
      if (!px || !px.data || px.data.length < 3) {
        overlay.sampleFailed()
        return
      }
      overlay.sampled(px.data[0], px.data[1], px.data[2], px.data[3], p.gen)
    }
  }
}
