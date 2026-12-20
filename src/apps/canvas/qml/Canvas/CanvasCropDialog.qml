pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Image crop editor. Crop fractions live in source-image coordinates, while
// the shape's page-space box stays fixed; this dialog shows the whole source
// so the user can choose the window that fills that box. The preview and the
// committed document both use the same normalized rectangle.
Item {
  id: root

  property var host: null
  property string shapeId: ""
  signal closed()

  readonly property var shape: {
    if (root.host === null || root.shapeId === "") return null
    return root.host.doc.shapes[root.shapeId] || null
  }
  readonly property var asset: {
    const s = root.shape
    if (s === null || !s.assetId || root.host === null) return null
    return root.host.doc.assets[s.assetId] || null
  }
  readonly property real imageW: root.asset !== null ? Math.max(1, root.asset.w) : (root.shape !== null ? Math.max(1, root.shape.w) : 1)
  readonly property real imageH: root.asset !== null ? Math.max(1, root.asset.h) : (root.shape !== null ? Math.max(1, root.shape.h) : 1)

  property real cropLeft: 0
  property real cropTop: 0
  property real cropRight: 1
  property real cropBottom: 1
  property point _dragStart: Qt.point(0, 0)
  property real _dragLeft: 0
  property real _dragTop: 0
  property real _dragRight: 1
  property real _dragBottom: 1
  property real _loadedLeft: 0
  property real _loadedTop: 0
  property real _loadedRight: 1
  property real _loadedBottom: 1

  // Applying is meaningful only after the window has moved. The baseline is
  // the crop the dialog opened with, so reopening an already-cropped image
  // also keeps the primary action quiet until the user changes it.
  readonly property bool cropDirty: Math.abs(root.cropLeft - root._loadedLeft) > 0.0001
    || Math.abs(root.cropTop - root._loadedTop) > 0.0001
    || Math.abs(root.cropRight - root._loadedRight) > 0.0001
    || Math.abs(root.cropBottom - root._loadedBottom) > 0.0001

  // Size the card around the source instead of giving every image the same
  // tall dialog. The margins around the image are what keep the corner grab
  // points inside the card's clip, so they are part of the size rather than
  // empty space above and below the source.
  readonly property real _availableWidth: Math.max(1,
    Math.min(680, Math.max(300, root.width - 48)) - 2 * Ui.outerPad)
  readonly property real _maxPreviewHeight: Math.max(60,
    root.height - 48 - 2 * Ui.outerPad - 112)
  readonly property real _imageScale: Math.min(1,
    root._availableWidth / root.imageW,
    root._maxPreviewHeight / root.imageH)
  readonly property real _previewWidth: root.imageW * root._imageScale
  readonly property real _previewHeight: root.imageH * root._imageScale
  readonly property real _cardWidth: Math.min(680,
    Math.max(300, root._previewWidth + 2 * Ui.outerPad))
  readonly property real _cardHeight: Math.min(root.height - 48,
    Math.max(160, root._previewHeight + 112))

  visible: root.shapeId !== "" && root.shape !== null
  anchors.fill: parent
  z: 330
  focus: root.visible

  onShapeIdChanged: {
    if (root.shapeId !== "") {
      root._load()
      root.forceActiveFocus()
    }
  }
  onVisibleChanged: if (root.visible) root.forceActiveFocus()
  Keys.onEscapePressed: root.closed()

  function _load() {
    const c = root.shape !== null ? root.shape.crop : null
    root.cropLeft = c && c.topLeft ? Math.max(0, Math.min(1, Number(c.topLeft.x))) : 0
    root.cropTop = c && c.topLeft ? Math.max(0, Math.min(1, Number(c.topLeft.y))) : 0
    root.cropRight = c && c.bottomRight ? Math.max(0, Math.min(1, Number(c.bottomRight.x))) : 1
    root.cropBottom = c && c.bottomRight ? Math.max(0, Math.min(1, Number(c.bottomRight.y))) : 1
    if (root.cropRight <= root.cropLeft) root.cropRight = Math.min(1, root.cropLeft + 0.05)
    if (root.cropBottom <= root.cropTop) root.cropBottom = Math.min(1, root.cropTop + 0.05)
    root._loadedLeft = root.cropLeft
    root._loadedTop = root.cropTop
    root._loadedRight = root.cropRight
    root._loadedBottom = root.cropBottom
  }

  function _clampCrop() {
    root.cropLeft = Math.max(0, Math.min(0.98, root.cropLeft))
    root.cropTop = Math.max(0, Math.min(0.98, root.cropTop))
    root.cropRight = Math.max(root.cropLeft + 0.02, Math.min(1, root.cropRight))
    root.cropBottom = Math.max(root.cropTop + 0.02, Math.min(1, root.cropBottom))
  }

  Rectangle {
    anchors.fill: parent
    color: Ui.tint("background_0", 0.72)
  }

  MouseArea {
    anchors.fill: parent
    onClicked: root.closed()
    onWheel: wheel => wheel.accepted = true
  }

  SoftShadow { host: cropCard; z: 1 }

  Card {
    id: cropCard
    objectName: "canvasCropCard"

    anchors.centerIn: parent
    width: root._cardWidth
    height: root._cardHeight
    z: 2

    Item {
      anchors.fill: cropCard.contentArea

      Text {
        id: cropTitle
        objectName: "canvasCropTitle"

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        text: "Crop image"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontL + 5
        font.bold: true
      }

      Item {
        id: cropFooter
        objectName: "canvasCropFooter"

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        height: 34

        Text {
          id: cropSummary
          objectName: "canvasCropSummary"
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          visible: cropFooter.width > 400
          text: "Crop " + Math.round((root.cropRight - root.cropLeft) * 100) + "% × "
            + Math.round((root.cropBottom - root.cropTop) * 100) + "%"
          color: Ui.tint("foreground_1", 0.62)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontXs
        }

        // The action strip owns the right edge. It cannot push outside the
        // card even when the crop summary is visible, because its width is
        // independent of the flexible text beside it.
        Row {
          id: cropButtons
          objectName: "canvasCropButtons"

          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          spacing: 8

          Button {
            id: cancelCrop
            objectName: "canvasCropCancel"
            label: "Cancel"
            variant: "outline"
            padH: Ui.s
            onClicked: root.closed()
          }
          Button {
            id: applyCrop
            objectName: "canvasCropApply"
            label: "Apply crop"
            variant: "primary"
            padH: Ui.s
            enabled: root.cropDirty
            onClicked: {
              if (root.host !== null && root.shapeId !== "")
                root.host.setImageCrop(root.shapeId, {
                  topLeft: { x: root.cropLeft, y: root.cropTop },
                  bottomRight: { x: root.cropRight, y: root.cropBottom }
                })
              root.closed()
            }
          }
        }
      }

      Item {
        id: preview
        objectName: "canvasCropPreview"

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: cropTitle.bottom
        anchors.topMargin: 14
        anchors.bottom: cropFooter.top
        anchors.bottomMargin: 14

        // The source is shown at its own size when it fits, and scaled down
        // only when the card cannot contain it. There is deliberately no
        // inner plate: the image itself is the dialog's preview surface. The
        // item is not clipped: the corner handles straddle the image edge by
        // half their size and live in the margins around it.
        Image {
          id: previewImage
          objectName: "canvasCropImage"

          anchors.centerIn: parent
          width: root._previewWidth
          height: root._previewHeight
          source: root.asset !== null ? root.asset.src : ""
          fillMode: Image.Stretch
          asynchronous: true
          cache: false
        }

        Item {
          id: imageLayer

          anchors.centerIn: parent
          width: previewImage.width
          height: previewImage.height
          visible: previewImage.status === Image.Ready && previewImage.width > 0

          readonly property real cropX: root.cropLeft * width
          readonly property real cropY: root.cropTop * height
          readonly property real cropW: Math.max(1, (root.cropRight - root.cropLeft) * width)
          readonly property real cropH: Math.max(1, (root.cropBottom - root.cropTop) * height)

          Rectangle {
            x: 0
            y: 0
            width: imageLayer.width
            height: Math.max(0, imageLayer.cropY)
            color: Ui.tint("background_0", 0.64)
          }
          Rectangle {
            x: 0
            y: imageLayer.cropY + imageLayer.cropH
            width: imageLayer.width
            height: Math.max(0, imageLayer.height - imageLayer.cropY - imageLayer.cropH)
            color: Ui.tint("background_0", 0.64)
          }
          Rectangle {
            x: 0
            y: imageLayer.cropY
            width: Math.max(0, imageLayer.cropX)
            height: imageLayer.cropH
            color: Ui.tint("background_0", 0.64)
          }
          Rectangle {
            x: imageLayer.cropX + imageLayer.cropW
            y: imageLayer.cropY
            width: Math.max(0, imageLayer.width - imageLayer.cropX - imageLayer.cropW)
            height: imageLayer.cropH
            color: Ui.tint("background_0", 0.64)
          }

          Rectangle {
            id: cropRect

            x: imageLayer.cropX
            y: imageLayer.cropY
            width: imageLayer.cropW
            height: imageLayer.cropH
            color: "transparent"
            border.width: 2
            border.color: Ui.solid("accent")

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.SizeAllCursor
              onPressed: mouse => {
                const p = mapToItem(imageLayer, mouse.x, mouse.y)
                root._dragStart = p
                root._dragLeft = root.cropLeft
                root._dragTop = root.cropTop
                root._dragRight = root.cropRight
                root._dragBottom = root.cropBottom
              }
              onPositionChanged: mouse => {
                if (!pressed) return
                const p = mapToItem(imageLayer, mouse.x, mouse.y)
                const dx = Math.max(-root._dragLeft,
                  Math.min(1 - root._dragRight, (p.x - root._dragStart.x) / imageLayer.width))
                const dy = Math.max(-root._dragTop,
                  Math.min(1 - root._dragBottom, (p.y - root._dragStart.y) / imageLayer.height))
                root.cropLeft = root._dragLeft + dx
                root.cropRight = root._dragRight + dx
                root.cropTop = root._dragTop + dy
                root.cropBottom = root._dragBottom + dy
              }
            }
          }

          component CornerHandle: Rectangle {
            id: handle

            required property string corner
            objectName: "canvasCropHandle_" + corner
            width: 14
            height: 14
            // The grab points follow the session's global corner rounding,
            // instead of being hard-coded circles even when the shell is
            // configured square.
            radius: RoundingPolicy.radius
            color: Ui.solid("background_0")
            border.width: 2
            border.color: Ui.solid("accent")
            x: handle.corner.indexOf("l") !== -1
              ? cropRect.x - width / 2 : cropRect.x + cropRect.width - width / 2
            y: handle.corner.indexOf("t") !== -1
              ? cropRect.y - height / 2 : cropRect.y + cropRect.height - height / 2

            MouseArea {
              anchors.fill: parent
              cursorShape: handle.corner === "tl" || handle.corner === "br"
                ? Qt.SizeFDiagCursor : Qt.SizeBDiagCursor

              onPositionChanged: mouse => {
                if (!pressed) return
                const p = mapToItem(imageLayer, mouse.x, mouse.y)
                const nx = Math.max(0, Math.min(1, p.x / imageLayer.width))
                const ny = Math.max(0, Math.min(1, p.y / imageLayer.height))
                if (handle.corner.indexOf("l") !== -1) root.cropLeft = Math.min(root.cropRight - 0.02, nx)
                else root.cropRight = Math.max(root.cropLeft + 0.02, nx)
                if (handle.corner.indexOf("t") !== -1) root.cropTop = Math.min(root.cropBottom - 0.02, ny)
                else root.cropBottom = Math.max(root.cropTop + 0.02, ny)
                root._clampCrop()
              }
            }
          }

          CornerHandle { corner: "tl" }
          CornerHandle { corner: "tr" }
          CornerHandle { corner: "bl" }
          CornerHandle { corner: "br" }
        }

        Text {
          anchors.centerIn: parent
          visible: previewImage.status === Image.Error
          text: "This image could not be displayed"
          color: Ui.tint("foreground_1", 0.7)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
        }
      }
    }
  }
}
