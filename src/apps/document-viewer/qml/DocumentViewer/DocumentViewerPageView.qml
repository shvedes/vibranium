pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import "DocumentViewerGeometry.js" as Geo
import "DocumentViewerUtils.js" as Utils
import "DocumentViewerOverlayPainter.js" as OverlayPainter

// One page in the continuous document viewport. The page image comes from the
// shared "documentviewer" image provider keyed by the render generation; the overlay
// Canvas paints transient controls only (selection, search hits, selection
// box, drafts, pending redactions and form field hints). All persistent
// annotations are rendered by MuPDF into the page image itself.
Item {
  id: root

  property var win: null
  property int page: 0

  readonly property var psize: win && win.pageSizes[page] ? win.pageSizes[page]
    : ({ width: 595, height: 842 })
  readonly property var dims: Geo.rotatedDims(psize.width, psize.height, win ? win.viewRotation : 0)
  readonly property real pageDispW: Math.max(24, dims[0] * (win ? win.zoom : 1))
  readonly property real pageDispH: Math.max(24, dims[1] * (win ? win.zoom : 1))
  readonly property string readyKey: win && win.readyKeys[page] ? win.readyKeys[page] : ""
  readonly property string imageSource: readyKey !== "" ? "image://documentviewer/" + readyKey : ""

  property real observedZoom: win ? win.zoom : 1
  property int observedLayoutRev: win ? win.layoutRev : 0

  width: parent ? parent.width : 0
  height: pageDispH + 24

  onPageChanged: if (win) win.ensurePageRender(page)
  onObservedZoomChanged: if (win) win.ensurePageRender(page)
  onObservedLayoutRevChanged: if (win) win.ensurePageRender(page)
  Component.onCompleted: if (win) win.ensurePageRender(page)

  Rectangle {
    id: pageSurface

    x: Math.round((parent.width - width) / 2)
    y: 12
    // Follow the slot rectangle so the page surface animates with the slot
    // during two-page view transitions.
    width: root.width
    height: Math.max(1, root.height - 24)
    radius: 3
    color: Utils.paperColor(root.win && root.win.invertMode)
    border.width: 1
    border.color: Ui.tint("foreground_1", 0.18)
    clip: true

    // Soft shadow simulated by a slightly offset darker ground rectangle.
    Rectangle {
      z: -1
      x: 5
      y: 6
      width: parent.width
      height: parent.height
      radius: parent.radius
      color: "#000000"
      opacity: 0.22
    }

    Image {
      id: pageImage

      anchors.fill: parent
      source: root.imageSource
      cache: true
      asynchronous: true
      smooth: true
      mipmap: false
      fillMode: Image.Stretch
    }

    Text {
      anchors.centerIn: parent
      visible: pageImage.status === Image.Error
        || (root.readyKey === "" && pageImage.status !== Image.Ready)
      text: pageImage.status === Image.Error
        ? "Could not render page " + Geo.pageLabel(root.page)
        : "Page " + Geo.pageLabel(root.page)
      color: Utils.mutedPageTextColor(root.win && root.win.invertMode)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontM
    }

    Canvas {
      id: overlayCanvas

      anchors.fill: parent
      antialiasing: true
      // P9 asks for Canvas.Coalesced. The Qt 6.12 RenderStrategy enum has
      // only Immediate, Threaded and Cooperative, so use Coalesced when the
      // runtime provides it and Threaded otherwise.
      // qmllint disable missing-property
      renderStrategy: {
        const coalesced = Canvas["Coalesced"]
        return coalesced !== undefined ? coalesced : Canvas.Threaded
      }
      // qmllint enable missing-property

      readonly property string paintToken: root.win
        ? String(root.win.overlayRev) + ":"
          + String(root.win.pageOverlayRevs[root.page] ?? 0) + ":"
          + String(root.win.searchRev) + ":" + root.readyKey
        : ""

      onPaintTokenChanged: requestPaint()
      onWidthChanged: requestPaint()
      onHeightChanged: requestPaint()
      onPaint: {
        const ctx = getContext("2d")
        ctx.clearRect(0, 0, width, height)
        if (root.win)
          OverlayPainter.paint(ctx, root.win, root.page, width, height)
      }
    }

    // Sticky-note tool preview: the final note icon is drawn by MuPDF
    // with its 16x16 pt /NOZOOM appearance box, scaled with the page zoom.
    Item {
      objectName: "documentViewerNoteCursorPreview"
      readonly property real side: 16 * Math.max(0.1, root.win ? root.win.zoom : 1)
      visible: root.win !== null && root.win.tool === "note"
        && !root.win.modalOpen && !root.win.spaceHeld
        && pageMouse.hoverX >= 0 && pageMouse.hoverY >= 0
      x: pageMouse.hoverX
      y: pageMouse.hoverY
      width: side
      height: side
      z: 5
      opacity: 0.5

      Canvas {
        objectName: "documentViewerNoteCursorPreviewIcon"
        anchors.fill: parent
        property string noteColor: root.win !== null ? String(root.win.noteColor ?? "#f1ac4b") : "#f1ac4b"
        onNoteColorChanged: requestPaint()
        onWidthChanged: requestPaint()
        onHeightChanged: requestPaint()
        onPaint: {
          const ctx = getContext("2d")
          ctx.clearRect(0, 0, width, height)
          const s = Math.max(4, Math.min(width, height))
          const unit = s / 16
          ctx.fillStyle = String(noteColor)
          ctx.fillRect(0, 0, s, s)
          ctx.strokeStyle = "#000000"
          ctx.lineWidth = Math.max(0.5, unit)
          ctx.strokeRect(ctx.lineWidth / 2, ctx.lineWidth / 2,
            s - ctx.lineWidth, s - ctx.lineWidth)
          ctx.fillStyle = "#000000"
          for (let i = 0; i < 4; i++)
            ctx.fillRect(s / 4, s / 4 + i * (s / 8), s / 2, unit)
        }
      }
    }

    // Signature tool preview follows the pointer with the exact default
    // signature footprint that a click will place.
    Item {
      id: signaturePreview
      objectName: "documentViewerSignatureCursorPreview"
      readonly property real z0: Math.max(0.05, root.win ? root.win.zoom : 1)
      readonly property var size: root.win !== null ? root.win._overlaySize(root.page)
        : ({ w: 595, h: 842 })
      readonly property bool drawn: root.win !== null && root.win.signatureKind === "drawn"
      readonly property bool keySig: root.win !== null && root.win.signatureKind === "key"
      readonly property real wPt: drawn
        ? Math.min(230, Math.max(120, size.w * 0.42))
        : Math.min(210, Math.max(110, size.w * 0.4))
      readonly property real hPt: drawn
        ? Math.max(32, wPt / Math.max(1.2, Math.min(6, Number(root.win?.signatureAspect) || 3.0)))
        : (keySig ? Math.max(42, wPt * 0.34) : Math.max(36, wPt * 0.34))
      readonly property real dispW: wPt * z0
      readonly property real dispH: hPt * z0
      visible: root.win !== null && root.win.tool === "signature"
        && root.win.hasSignature && !root.win.modalOpen && !root.win.spaceHeld
        && pageMouse.hoverX >= 0 && pageMouse.hoverY >= 0
      x: pageMouse.hoverX - width / 2
      y: pageMouse.hoverY - height / 2
      width: dispW
      height: dispH
      z: 5
      opacity: 0.45

      Text {
        objectName: "documentViewerTypedSignatureCursorText"
        anchors.fill: parent
        visible: !signaturePreview.drawn
        horizontalAlignment: Text.AlignHCenter
        verticalAlignment: Text.AlignVCenter
        text: root.win === null ? ""
          : (signaturePreview.keySig
            ? (String(root.win.signatureKeySubject ?? "") || "Digital signature")
            : String(root.win.signatureText ?? ""))
        color: root.win !== null ? String(root.win.signatureColor ?? "#1d1d1d") : "#1d1d1d"
        // Typed signature preview fonts match renderTypedSignatureImage()
        // in src/documentviewerdoc.cpp (DejaVu Serif / DejaVu Sans).
        font.family: root.win !== null && root.win.signatureStyle === "script" && !signaturePreview.keySig
          ? "DejaVu Serif" : "DejaVu Sans"
        font.italic: root.win !== null && root.win.signatureStyle === "script" && !signaturePreview.keySig
        font.bold: root.win !== null && (root.win.signatureStyle === "bold" || signaturePreview.keySig)
        font.pixelSize: Math.max(7, signaturePreview.dispH * (signaturePreview.keySig ? 0.3 : 0.58))
        elide: Text.ElideRight
      }

      Canvas {
        objectName: "documentViewerDrawnSignatureCursorCanvas"
        anchors.fill: parent
        visible: signaturePreview.drawn
        property var strokes: root.win !== null ? root.win.signatureStrokes : []
        property string color: root.win !== null ? String(root.win.signatureColor ?? "#1d1d1d") : "#1d1d1d"
        onStrokesChanged: requestPaint()
        onColorChanged: requestPaint()
        onWidthChanged: requestPaint()
        onHeightChanged: requestPaint()
        onPaint: {
          const ctx = getContext("2d")
          ctx.clearRect(0, 0, width, height)
          if (root.win === null) return
          const src = Utils.deepList(strokes)
          const scale = Math.max(1.2, Math.min(6, Number(root.win.signatureAspect) || 3.0))
          const k = Math.min(width / 3.0 * 0.34, height) / Math.max(0.01, height)
          ctx.strokeStyle = String(color)
          ctx.lineWidth = Math.max(1, Math.min(width, height) * 0.025)
          ctx.lineCap = "round"
          ctx.lineJoin = "round"
          for (let i = 0; i < src.length; i++) {
            const pts = Utils.list(src[i])
            if (pts.length < 2) continue
            ctx.beginPath()
            for (let j = 0; j < pts.length; j++) {
              const px = Number(pts[j][0]) * width
              const py = Number(pts[j][1]) * height
              if (j === 0) ctx.moveTo(px, py)
              else ctx.lineTo(px, py)
            }
            ctx.stroke()
          }
        }
      }
    }

    MouseArea {
      id: pageMouse

      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      hoverEnabled: true
      enabled: root.win !== null && !root.win.modalOpen
        && root.win.tool !== "hand" && !root.win.spaceHeld
      cursorShape: root.win ? root.win.cursorForPage(root.page) : Qt.ArrowCursor
      property real hoverX: -1
      property real hoverY: -1

      onPressed: mouse => {
        if (root.win === null) return
        if (mouse.button === Qt.RightButton) {
          const gp = mapToItem(null, mouse.x, mouse.y)
          root.win.pageRightClicked(root.page, mouse.x, mouse.y, gp.x, gp.y)
          mouse.accepted = true
          return
        }
        root.win.pagePressed(root.page, mouse.x, mouse.y)
      }
      onPositionChanged: mouse => {
        if (root.win === null) return
        pageMouse.hoverX = mouse.x
        pageMouse.hoverY = mouse.y
        if (mouse.buttons & Qt.LeftButton) {
          root.win.pageMoved(root.page, mouse.x, mouse.y)
        } else if (mouse.buttons === Qt.NoButton) {
          const gp = mapToItem(null, mouse.x, mouse.y)
          root.win.pageHovered(root.page, mouse.x, mouse.y, gp.x, gp.y)
        }
      }
      onReleased: mouse => {
        if (root.win && mouse.button === Qt.LeftButton)
          root.win.pageReleased(root.page, mouse.x, mouse.y)
      }
      onDoubleClicked: mouse => {
        if (root.win)
          root.win.pageDoubleClicked(root.page, mouse.x, mouse.y)
      }
      onExited: {
        pageMouse.hoverX = -1
        pageMouse.hoverY = -1
        if (root.win) root.win.pageHoverExited()
      }
      onCanceled: if (root.win) root.win.pageCanceled()
    }

    // Right-click must open the annotation menu with the Hand tool too.
    // Left-button events pass through to the scroll view for panning.
    MouseArea {
      id: handRightClick

      anchors.fill: parent
      acceptedButtons: Qt.RightButton
      enabled: root.win !== null && !root.win.modalOpen
        && (root.win.tool === "hand" || root.win.spaceHeld)

      onPressed: mouse => {
        if (root.win === null) return
        const gp = mapToItem(null, mouse.x, mouse.y)
        root.win.pageRightClicked(root.page, mouse.x, mouse.y, gp.x, gp.y)
        mouse.accepted = true
      }
    }
  }
}
