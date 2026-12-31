pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The fixed square artwork tile of the Icons view, shared by the File
// Manager grid and the File Picker grid: a solid tile ground, an optional
// checkerboard while a thumbnail's ink is still settling, the decoded
// raster kept at its own proportions, and the type glyph centred on the
// tile while no raster exists. Callers own the cell, the label slot, the
// selection chrome and the entry policy (engine, budgets, kind enablement
// and ink opacity); the tile owns only how the square itself paints.
Rectangle {
  id: root

  property var entry: null
  // The tile size (FileListLayout.artSize at the caller's zoom) and
  // the glyph mapping are caller policy with no neutral default:
  // every grid passes its own explicitly.
  required property real artSize
  property int zoom: 0
  required property var engine
  property bool thumbnailActive: true
  property bool thumbnailPaused: false
  property int thumbnailPriority: 1
  property bool kindEnabled: true
  property int remoteMaxBytes: 0
  property int localMaxBytes: -1
  required property string iconName
  required property string iconColorKey
  property real inkOpacity: 1
  // Status color keys painted as a slim segmented line on the tile's left
  // edge. Empty for callers without a status concept, leaving their tile
  // pixel-identical to before.
  property var signColors: []
  // An unreadable folder tints its artwork tile with a 70/30
  // background/red mix instead of washing the whole cell red.
  property bool restricted: false
  // Checkerboard shown while a thumbnail fades in over transparency (the
  // File Manager's staged ink). Zero keeps the tile on its solid ground.
  property real checkerOpacity: 0
  property bool checkerActive: true

  property string artObjectName: ""
  property string checkerboardObjectName: ""
  property string thumbnailObjectName: ""
  property string iconObjectName: ""

  objectName: root.artObjectName
  width: root.artSize
  height: root.artSize
  radius: RoundingPolicy.radius
  color: gridThumbnail.hasThumbnail ? "transparent"
    : root.restricted ? Ui.mix("background_2", "red", 0.3)
    : Ui.solid("background_2")
  clip: true

  Loader {
    anchors.fill: parent
    opacity: root.checkerOpacity
    active: root.checkerActive && opacity > 0
    sourceComponent: Canvas {
      id: checkerboard

      objectName: root.checkerboardObjectName
      readonly property color ink: Ui.tint("foreground_1", 0.18)
      readonly property real corner: root.radius
      onInkChanged: requestPaint()
      onCornerChanged: requestPaint()
      onWidthChanged: requestPaint()
      onHeightChanged: requestPaint()

      onPaint: {
        const ctx = checkerboard.getContext("2d")
        const square = 8
        const radius = Math.min(checkerboard.corner, width / 2, height / 2)
        ctx.clearRect(0, 0, width, height)
        ctx.save()
        ctx.beginPath()
        ctx.moveTo(radius, 0)
        ctx.arcTo(width, 0, width, height, radius)
        ctx.arcTo(width, height, 0, height, radius)
        ctx.arcTo(0, height, 0, 0, radius)
        ctx.arcTo(0, 0, width, 0, radius)
        ctx.closePath()
        ctx.clip()
        ctx.fillStyle = checkerboard.ink
        for (let y = 0; y < height; y += square) {
          const start = y % (square * 2) === 0 ? 0 : square
          for (let x = start; x < width; x += square * 2)
            ctx.fillRect(x, y, square, square)
        }
        ctx.restore()
      }
    }
  }

  FileThumbnail {
    id: gridThumbnail

    objectName: root.thumbnailObjectName
    anchors.fill: parent
    entry: root.entry
    opacity: root.inkOpacity
    active: root.thumbnailActive
    viewMode: "icons"
    paused: root.thumbnailPaused
    priority: root.thumbnailPriority
    zoom: root.zoom
    edge: Math.ceil(root.artSize * 2)
    engine: root.engine
    remoteMaxBytes: root.remoteMaxBytes
    localMaxBytes: root.localMaxBytes
    kindEnabled: root.kindEnabled
    // Icons keep the source's proportions inside the fixed square tile.
    // Cropping distorted every non-square image and video; the cell,
    // selection bounds and label slot are unchanged.
    fillMode: Image.PreserveAspectFit
  }

  Icon {
    anchors.centerIn: parent
    visible: gridThumbnail.showPlaceholder
    opacity: root.inkOpacity
    objectName: root.iconObjectName
    // The entry tile stays the same size; the glyph gets a little more of
    // it so folders and file types read at a glance without making the
    // grid denser.
    size: Math.round(root.artSize * 0.58)
    name: root.iconName
    colorKey: root.iconColorKey
    asynchronous: false
  }

  Item {
    id: signBar

    visible: root.signColors.length > 0
    anchors.horizontalCenter: parent.horizontalCenter
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 4
    width: Math.max(20, Math.min(44, root.artSize * 0.56))
    height: 2

    Repeater {
      model: root.signColors

      Rectangle {
        required property int index
        required property var modelData

        readonly property int count: root.signColors.length
        readonly property real gap: count > 1 ? 2 : 0

        width: Math.max(2, (signBar.width - gap * (count - 1)) / count)
        height: signBar.height
        x: index * (width + gap)
        radius: height / 2
        color: modelData
      }
    }
  }
}
