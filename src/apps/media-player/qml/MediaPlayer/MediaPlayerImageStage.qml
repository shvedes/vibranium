pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Vibranium.Common.Ui 1.0
import "lib/ViewMath.js" as ViewMath

// The Media Player's photo stage: the blurred backdrop, the graded image
// layer, its transform host, the still/animated/tile decoders, the outgoing
// slide crossfade, the ink and crop surfaces, and the picture's shadow. All
// document and view state stays with the holder; this item reads
// `root.holder` and routes every gesture back, publishing its live geometry
// through aliases so shortcuts, chrome and docks follow the same transforms
// without reaching inside.
Item {
  id: root

  required property var holder
  required property var viewport
  required property bool dropActive
  required property bool dropSupported

  readonly property alias stageBackdrop: canvasBackdrop
  readonly property alias stageVectorProbe: vectorProbe
  readonly property alias stageImage: imageStage
  readonly property alias stageImg: img
  readonly property alias stageTiles: tilesGrid
  readonly property alias stageAnnotations: annotations
  readonly property alias stageSlidePicture: slidePicture

  component PhotoBackdrop: Item {
    id: ground

    property alias source: image.source
    readonly property alias status: image.status
    readonly property real shrink: Math.max(1, Math.max(width, height) / 256)

    clip: true

    Image {
      id: image

      width: Math.max(1, ground.width / ground.shrink)
      height: Math.max(1, ground.height / ground.shrink)
      anchors.centerIn: parent
      scale: ground.shrink
      sourceSize.width: Math.round(width)
      sourceSize.height: Math.round(height)
      asynchronous: true
      retainWhileLoading: true
      cache: false
      smooth: true
      fillMode: Image.PreserveAspectCrop
      layer.enabled: true
      layer.effect: MultiEffect {
        blurEnabled: true
        blurMax: 96
        blur: 1.0
        autoPaddingEnabled: false
      }
    }

    Rectangle {
      anchors.fill: parent
      visible: image.status === Image.Ready || image.paintedWidth > 0
      color: Ui.tint("background_0", 0.64)
    }
  }


  PhotoBackdrop {
    id: canvasBackdrop

    anchors.fill: root
    // Backend presentation: no frontend decode of the source at
    // all — the blurred backdrop would otherwise attempt a
    // full-size Qt decode of the very file the tiles exist to
    // avoid decoding (and log its allocation failure). The
    // tiles' own preview covers the stage meanwhile.
    source: root.holder.hasFile && !root.holder.isMedia && !root.holder._tilesMode ? root.holder.currentFile : ""
    opacity: (1 - root.holder.pageShift) * root.holder.photoOpacity
    onStatusChanged: {
      if (root.holder._switchingFile
      && (canvasBackdrop.status === Image.Ready || canvasBackdrop.status === Image.Error))
        root.holder._noteSwitchLanded()
    }
  }

  // drag-over highlight. It sits above the blurred backdrop and below the
  // photo stage (z: 1) so an open photo still shows the border around it;
  // the warning state is live while the pointer is over the window, so an
  // unsupported video or text file never reaches the decoder.
  Rectangle {
    anchors.fill: parent
    anchors.margins: 10
    visible: root.dropActive
    color: Ui.tint(root.dropSupported ? "accent" : "red", 0.10)
    border.color: Ui.solid(root.dropSupported ? "accent" : "red")
    border.width: 1
  }
  Column {
    anchors.horizontalCenter: parent.horizontalCenter
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 90
    visible: root.dropActive
    spacing: 5

    Text {
      anchors.horizontalCenter: parent.horizontalCenter
      text: root.dropSupported ? "Drop to open" : "Unsupported file"
      color: root.dropSupported ? Ui.solid("foreground_0")
                                : Ui.solid("red")
      font.pixelSize: Ui.fontL
      font.family: Ui.fontFamily
      font.weight: Font.DemiBold
    }
    Text {
      anchors.horizontalCenter: parent.horizontalCenter
      visible: !root.dropSupported
      text: "Choose an image, video or audio file"
      color: Ui.tint("foreground_0", 0.58)
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
    }
  }

  // Vector probe at natural size. The main view below rasterizes vectors
  // at display size (see `vecRaster`); the probe is what reports the
  // intrinsic size that computation needs, because the main view's own
  // `sourceSize` is the raster size once set and not the natural
  // one. Gated on `isVector` so raster photos never pay for a second
  // decode. Invisible but still loads: visibility gates painting, not
  // loading (measured).
  Image {
    id: vectorProbe

    visible: false
    source: root.holder.isVector ? root.holder.currentFile : ""
    asynchronous: true
    cache: false
  }


Item {
  id: imageStage

  visible: !root.holder.isMedia

  anchors.fill: root
  // Above the backdrop but below the welcome page.
  z: 1
  // Home is a cross-fade, not a slide: the stage (picture, ink and all)
  // fades out where it stands while the welcome fades in over it.
  // homeShift already animates, so the opacity is free of a second
  // clock, and neither page moves under the pointer.
  opacity: 1 - root.holder.pageShift
  // The layer is the grade's only cost: with every slider at rest
  // the image is drawn directly, and an active grade re-renders the
  // image and its ink into one texture. MultiEffect's brightness,
  // contrast and saturation are GPU uniforms, so a drag updates the
  // picture without a decode or a canvas repaint.
  layer.enabled: root.holder.editAdjusted
  layer.effect: MultiEffect {
    brightness: root.holder.adjustBrightness
    contrast: root.holder.adjustContrast
    saturation: root.holder.adjustSaturation
    autoPaddingEnabled: false
  }

  // The transform host for both decoders. Still photos use a plain
  // Image, whose async reader leaves the GUI thread free; only a
  // format that can actually animate uses AnimatedImage, whose loader
  // holds that thread for a full-size raster even when asynchronous.
  // Keeping the transform here gives both decoders the same fit, zoom,
  // pan, fade and rotation chain, and the idle child carries an empty
  // source.
  Item {
    id: img

    // The `status` property below publishes the standard
    // statusChanged signal, which is what the file-switch latch and
    // the deferred settle listen for.
    readonly property var activeImage: root.holder.isAnimated ? animatedImage : staticImage
    // Guard the proxies: a binding can be evaluated while the child
    // items are still being built, when neither id is addressable yet.
    readonly property url source: activeImage ? activeImage.source : ""
    readonly property int status: activeImage ? activeImage.status : Image.Null
    readonly property size sourceSize: activeImage
      ? activeImage.sourceSize : Qt.size(0, 0)
    readonly property real paintedWidth: activeImage ? activeImage.paintedWidth : 0
    readonly property real paintedHeight: activeImage ? activeImage.paintedHeight : 0
    // The full source extent, independent of the visible crop. The
    // decoder children keep this size and are shifted by the crop
    // origin; the transform host itself is the cropped viewport.
    // Painted extent, not sourceSize, is the reliable raster answer:
    // a sourceSize that has not landed yet is 0 even while the decoder
    // already paints the frame, and using it here collapsed the whole
    // host (and its shadow) to one pixel.
    readonly property real sourceW: root.holder._tilesMode
      ? Math.max(1, Number(root.holder._imageInfo.width ?? 1))
      : root.holder.isVector
      ? (vectorProbe.implicitWidth > 0 ? vectorProbe.implicitWidth : 1)
      : (sourceSize.width > 0 ? sourceSize.width
        : (paintedWidth > 0 ? paintedWidth : 1))
    readonly property real sourceH: root.holder._tilesMode
      ? Math.max(1, Number(root.holder._imageInfo.height ?? 1))
      : root.holder.isVector
      ? (vectorProbe.implicitHeight > 0 ? vectorProbe.implicitHeight : 1)
      : (sourceSize.height > 0 ? sourceSize.height
        : (paintedHeight > 0 ? paintedHeight : 1))
    readonly property real viewW: root.holder.cropApplied
      ? Math.max(1, Math.min(root.holder.cropViewW, sourceW))
      : (root.holder.isVector ? sourceW : (paintedWidth > 0 ? paintedWidth : sourceW))
    readonly property real viewH: root.holder.cropApplied
      ? Math.max(1, Math.min(root.holder.cropViewH, sourceH))
      : (root.holder.isVector ? sourceH : (paintedHeight > 0 ? paintedHeight : sourceH))

    width: img.viewW
    height: img.viewH
    // The decoders clip themselves below; this host stays unclipped so
    // the crop handles can paint over the picture's edge.
    clip: false
    // The anchor-locked pan of a wheel zoom: derived from the live
    // scale, so the point under the pointer stays fixed for the whole
    // tween. An idle view uses the committed pan. The rotation is
    // undone and reapplied around the picture's centre, which is what
    // makes the relation hold at any angle.
    function anchorPanX(scale) {
      return ViewMath.anchorPan(root.holder._zoomLocalX, root.holder._zoomLocalY,
        root.holder._zoomAnchorX, root.holder._zoomAnchorY, img.fitCenterY,
        root.viewport.width, root.holder.rotationAnim, scale).x
    }
    function anchorPanY(scale) {
      return ViewMath.anchorPan(root.holder._zoomLocalX, root.holder._zoomLocalY,
        root.holder._zoomAnchorX, root.holder._zoomAnchorY, img.fitCenterY,
        root.viewport.width, root.holder.rotationAnim, scale).y
    }
    readonly property real panLiveX: root.holder._zoomAnchored
      ? img.anchorPanX(root.holder.viewScale) : root.holder.panX
    // The fit centre is not the viewport centre when the chrome takes
    // a band off the top and bottom: the picture is centred in the
    // free area, and the zoom anchor is measured from that same centre.
    readonly property real fitFreeH: Math.max(1,
      root.viewport.height - root.holder.fitTop - root.holder.fitBottom)
    readonly property real fitW: Math.max(1,
      root.viewport.width - 2 * root.holder.fitPad)
    readonly property real fitH: Math.max(1,
      fitFreeH - 2 * root.holder.fitPad)
    // The picture is centred in the uncovered area, not in the padded
    // one: subtracting the pad from the height must not lift it.
    readonly property real fitCenterY: root.holder.fitTop + fitFreeH / 2
    readonly property real panLiveY: root.holder._zoomAnchored
      ? img.anchorPanY(root.holder.viewScale) : root.holder.panY
    rotation: root.holder.rotationAnim
    scale: root.holder.viewScale
    x: root.viewport.width / 2 - width / 2 + img.panLiveX
    y: img.fitCenterY - height / 2 + img.panLiveY
    // The compositor follows the same reveal for the photo and its
    // backdrop. A vector keeps painted pixels during re-rasterization.
    readonly property bool hasPixels: root.holder._tilesMode
      ? tilesGrid.ready
      : status === Image.Ready || (root.holder.isVector && paintedWidth > 0)
    opacity: root.holder.photoOpacity

    // The scale that fits, measured against the ROTATED painted
    // extent: a 90 or 270 degree turn swaps which source dimension
    // is the horizontal one, and fitting against the unrotated pair
    // is what made a portrait shot overflow the window sideways
    // after a rotation. paintedWidth/Height (not sourceSize) are
    // the inputs: sourceSize is the decode size and collapses on
    // every re-decode (rotation and zoom steps re-decode with
    // cache:false), which fed the collapse back through width and
    // oscillated the viewport until the decode landed. The painted
    // extent is the compositor's own landed answer, so the fit
    // holds still across the decode gap. The chain stays acyclic:
    // width feeds painted, painted feeds fitScale, fitScale feeds
    // scale, and nothing feeds back into width.
    //
    // Vectors do not use the painted extent: their raster IS the
    // `vecRaster` size below, so fitting against painted would fit
    // the raster against itself and always answer ~1. They fit
    // against the probe's intrinsic extent instead (`vecFit`), which
    // is also what `zoomIn`/`zoomOut` step off (they read this very
    // property) and what the status bar prints.
    // Device pixels per logical one for this window (same mechanism
    // as ClipboardPreview's preview pane): the raster is sized in
    // device pixels and the item in logical ones, so without this a
    // scale=2 output would show a logical-sized raster scaled up by
    // the compositor.
    readonly property real vecDpr: Window.window ? Window.window.devicePixelRatio : 1

    // The vector fit, measured against the probe's rotated footprint
    // for the same reason the raster fit uses the animated painted
    // one. Using only the target 90/270 axes would let a vector's
    // corners leave the viewport during the turn, because the
    // footprint is widest at 45 degrees. Falls back to 1.0 while the
    // probe has not landed; the raster below stays `undefined` until
    // then, so the fallback only steadies the scale for a frame,
    // never a decode.
    readonly property real vecFit: ViewMath.vectorFit(
      root.holder.cropApplied ? width : vectorProbe.implicitWidth,
      root.holder.cropApplied ? height : vectorProbe.implicitHeight,
      img.fitW, img.fitH, root.viewport.width, root.holder.rotationAnim)

    // The vector scale in effect: the animated view scale, so a
    // vector rasterises at the size it is actually drawn at during a
    // zoom or fit transition.
    readonly property real vecEff: root.holder.viewScale

    // The vector raster size in device pixels: the logical display
    // extent (`width`/`height` times the effective scale) times the
    // DPR, bucketed. Both sides scale by the ONE long-side factor so
    // the request stays exactly proportional to the intrinsic aspect:
    // rounding each side independently would ask for a different
    // aspect, and unlike raster photos (which fit a mismatched
    // request within, preserving aspect) vectors stretch to exactly
    // the requested size (measured). (0, 0) while the probe has not
    // landed, which keeps `sourceSize` at `undefined` (natural) for
    // that first frame instead of rasterizing a 1x1 fallback.
    readonly property size vecRaster: {
      if (!root.holder.isVector) return Qt.size(0, 0)
      const r = ViewMath.vectorRaster(vectorProbe.implicitWidth,
        vectorProbe.implicitHeight, vecEff, vecDpr, ViewMath.bucketLong)
      return Qt.size(r.width, r.height)
    }

    readonly property real fitScale: root.holder.isVector ? vecFit
      : ViewMath.fitScale(
        (root.holder.cropApplied || root.holder._tilesMode) ? width : paintedWidth,
        (root.holder.cropApplied || root.holder._tilesMode) ? height : paintedHeight,
        img.fitW, img.fitH, root.viewport.width, root.holder.rotationAnim)

    // Only the picture is clipped to the cropped view. The crop
    // overlay is a sibling of this clip, not a child of it, so a
    // handle centred on the edge is not cut in half.
    Item {
      anchors.fill: parent
      clip: true
      opacity: annotations.compositedPhotoReady ? 0 : 1

    // Large photographs: backend-decoded tiles in source
    // coordinates, shifted by the crop origin exactly like the
    // still decoder below. Invisible (and unrequested) on the
    // ordinary path.
    MediaPlayerTileGrid {
      id: tilesGrid

      visible: root.holder._tilesMode
      x: -root.holder.cropOffsetX
      y: -root.holder.cropOffsetY
      width: root.holder._tilesMode ? img.sourceW : 0
      height: root.holder._tilesMode ? img.sourceH : 0
      backend: root.holder.backend
      path: root.holder.currentPath
      sourceW: root.holder._tilesMode ? img.sourceW : 0
      sourceH: root.holder._tilesMode ? img.sourceH : 0
      viewScale: root.holder.viewScale
      viewRotation: root.holder.rotationAnim
      viewportItem: root.viewport
    }

    // Still photos: the common case, and the one that must never hold
    // the shell while it decodes.
    Image {
      id: staticImage

      x: -root.holder.cropOffsetX
      y: -root.holder.cropOffsetY
      // Raster photos keep their natural implicit size; vectors need
      // the intrinsic probe size because their raster can be larger.
      width: root.holder.isVector ? img.sourceW : implicitWidth
      height: root.holder.isVector ? img.sourceH : implicitHeight
      source: root.holder.isMedia || root.holder.isAnimated || root.holder._tilesMode
        || root.holder._imageInfoPending ? "" : root.holder.currentFile
      // Vectors rasterize larger than the item (see `vecRaster`), so
      // they map the raster onto the item rect: Pad draws the raster
      // unscaled, which shows a blown-up central crop. Raster photos
      // decode at their natural size, which already matches the item,
      // so both modes paint them identically.
      fillMode: root.holder.isVector ? Image.PreserveAspectFit : Image.Pad
      asynchronous: true
      smooth: true
      // Uncached: switching files must not retain a full-resolution
      // pixmap for every previous picture in the shared cache.
      cache: false
      // Keep the landed frame while a vector re-rasterizes underneath;
      // scoped to vectors so raster switches keep their blank-then-
      // paint handoff.
      retainWhileLoading: root.holder.isVector
      sourceSize: root.holder.isVector && img.vecRaster.width > 0 ? img.vecRaster : undefined
    }

    // Animated files only. Its loader blocks the GUI thread for a
    // full-size raster even with `asynchronous: true` (measured), which
    // is exactly the shell-wide freeze a photo must not cause.
    AnimatedImage {
      id: animatedImage

      x: -root.holder.cropOffsetX
      y: -root.holder.cropOffsetY
      width: root.holder.isVector ? img.sourceW : implicitWidth
      height: root.holder.isVector ? img.sourceH : implicitHeight
      source: root.holder.isAnimated ? root.holder.currentFile : ""
      fillMode: root.holder.isVector ? Image.PreserveAspectFit : Image.Pad
      asynchronous: true
      smooth: true
      cache: false
      retainWhileLoading: root.holder.isVector
      sourceSize: root.holder.isVector && img.vecRaster.width > 0 ? img.vecRaster : undefined
      // Gated on the window being mapped as well as on the application
      // being active: an animated image must stop decoding when the
      // viewer is closed, not for as long as the shell is active.
      playing: root.holder.win.visible && Qt.application.state === Qt.ApplicationActive
    }
    }

  }

  // Warm a bounded copy of the current slide while it is on screen.
  // Its transform and source stay fixed throughout the next reveal.
  Item {
    id: slideCrossfade

    anchors.fill: parent
    // The incoming-file branch stays empty in backend
    // presentation: warming it would frontend-decode the very
    // source the tiles path exists to avoid. The outgoing
    // slide above still crossfades from its captured source.
    readonly property url warmSource: root.holder._slideFrom !== null ? root.holder._slideFrom.source
      : (!root.holder._tilesMode && root.holder.slideActive && root.holder.animOn && !root.holder.isMedia
        ? root.holder.currentFile : "")
    opacity: root.holder._slideFrom !== null ? 1 - root.holder.photoReveal : 0
    visible: opacity > 0

    Rectangle {
      anchors.fill: parent
      color: Ui.solid("background_0")
    }

    PhotoBackdrop {
      anchors.fill: slideCrossfade
      source: slideCrossfade.warmSource
    }

    RectangularShadow {
      x: slidePicture.x
      y: slidePicture.y
      width: slidePicture.width
      height: slidePicture.height
      rotation: slidePicture.rotation
      scale: slidePicture.scale
      color: "#a0000000"
      blur: 32
    }

    Image {
      id: slidePicture

      source: slideCrossfade.warmSource
      x: root.holder._slideFrom?.x ?? img.x
      y: root.holder._slideFrom?.y ?? img.y
      width: root.holder._slideFrom?.width ?? img.width
      height: root.holder._slideFrom?.height ?? img.height
      scale: root.holder._slideFrom?.scale ?? img.scale
      rotation: root.holder._slideFrom?.rotation ?? img.rotation
      sourceSize: Qt.size(1920, 1920)
      asynchronous: true
      cache: false
      fillMode: Image.PreserveAspectFit
      smooth: true
    }
  }

  // The annotation surface sits above the picture and derives its
  // own display geometry from the image's transforms, so zoom, pan
  // and rotation need no second mapping. Only edit mode gives it a
  // tool; with no tool the pan area keeps the pointer.
  MediaPlayerAnnotations {
    id: annotations

    visible: root.holder.editMode && root.holder.hasFile
    docWidth: Math.max(1, img.width)
    docHeight: Math.max(1, img.height)
    centerX: img.x + img.width / 2
    centerY: img.y + img.height / 2
    viewScale: root.holder.viewScale
    imageRotation: root.holder.rotationAnim
    docOffsetX: root.holder.cropOffsetX
    docOffsetY: root.holder.cropOffsetY
    photoSource: root.holder.currentFile
    photoWidth: img.sourceW
    photoHeight: img.sourceH
    blurPlateSource: root.holder.blurPlateUrl
    blurPlateK: root.holder.blurPlateK
    tool: root.holder.editMode ? root.holder.editTool : ""
    ink: root.holder.editInk
    penWidth: root.holder.editPenWidth
    fontSize: root.holder.editFontSize
    // A crop frame owns the pointer while it is being drawn; the ink
    // surface comes back on Apply, with every stroke intact.
    interactive: root.holder.editMode && !root.holder.exportBusy && !root.holder.cropActive
      && root.holder.editTool !== "pan"
    onHistoryCommitted: root.holder.cropRedoStack = []
    onZoomStepped: function(direction, anchorX, anchorY) {
      if (direction > 0) root.holder.zoomIn(anchorX, anchorY)
      else root.holder.zoomOut(anchorX, anchorY)
    }
  }

  // Crop sits above the ink, not inside the picture. Its dim plates
  // must cover annotations outside the frame too, and its handles must
  // not be clipped by the image viewport. The layer mirrors the
  // image's transform so the frame still moves, turns and zooms with
  // the document.
  Item {
    id: cropLayer

    x: img.x
    y: img.y
    width: img.width
    height: img.height
    rotation: img.rotation
    scale: img.scale
    visible: root.holder.cropActive

    MediaPlayerCropOverlay {
      anchors.fill: parent
      viewScale: root.holder.viewScale
      cropActive: root.holder.cropActive
      frame: root.holder.cropActive ? root.holder.cropDraft : null
      onFrameEdited: function(frame) { root.holder.cropDraft = frame }
    }
  }
}

// The picture's own shadow, outside imageStage so an active photo grade
// does not tint it. Geometry mirrors the image's transform, including
// the live rotation and zoom, so the plate stays under the picture
// through every gesture instead of being baked into its texture.
RectangularShadow {
  x: img.x
  y: img.y
  width: Math.max(1, img.width)
  height: Math.max(1, img.height)
  rotation: img.rotation
  scale: img.scale
  visible: root.holder.hasFile && !root.holder._switchingFile
    && (img.status === Image.Ready || (root.holder._tilesMode && tilesGrid.ready)
      || (root.holder.isVector && img.paintedWidth > 0))
  opacity: (1 - root.holder.pageShift) * root.holder.photoOpacity
  color: "#a0000000"
  blur: 32
  // Between the backdrop and the picture: a negative z put it behind
  // the backdrop, which is opaque enough to hide the shadow entirely.
  z: 0
}
}
