pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The small artwork at the head of a list/details row, shared by the File
// Manager and the File Picker: a thumbnail raster cropped into the icon
// slot while one exists, otherwise the entry's type glyph at the slot
// size. Callers own the row, its selection and its label; this owns only
// the square the glyph or raster paints in.
Item {
  id: root

  required property var entry
  required property int iconSize
  property int zoom: 0
  property bool thumbnailsActive: true
  property bool thumbnailsPaused: false
  // The thumbnail policy's view ("list" or "details") and the glyph's
  // ink are caller policy with no neutral default: every row passes
  // its own explicitly.
  required property string viewMode
  property bool kindEnabled: true
  property int remoteMaxBytes: 0
  property int localMaxBytes: -1
  required property var engine
  property string iconName: ""
  required property string iconColorKey
  property string thumbnailObjectName: ""

  width: root.iconSize
  height: root.iconSize

  Loader {
    id: thumbnailLoader

    anchors.fill: parent
    active: root.thumbnailsActive && root.entry.isDir !== true
      && root.kindEnabled
      && String(root.entry.path ?? "").startsWith("/")
    asynchronous: true
    sourceComponent: FileThumbnail {
      objectName: root.thumbnailObjectName
      entry: root.entry
      zoom: root.zoom
      viewMode: root.viewMode
      edge: Math.max(32, root.iconSize * 2)
      priority: 1
      paused: root.thumbnailsPaused
      engine: root.engine
      remoteMaxBytes: root.remoteMaxBytes
      localMaxBytes: root.localMaxBytes
      kindEnabled: root.kindEnabled
      fillMode: Image.PreserveAspectCrop
    }
  }

  Icon {
    anchors.fill: parent
    visible: thumbnailLoader.item?.showPlaceholder ?? true
    size: root.iconSize
    name: root.iconName
    colorKey: root.iconColorKey
    asynchronous: false
  }
}
