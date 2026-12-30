pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "MediaPlayerMeta.js" as Meta

// Bounded photograph thumbnail used by the viewer's strip and the welcome
// shelves. The single-reader queue (MediaPlayerThumbnailQueue.qml) owns the
// admission decision and calls `startDecode` when this card wins the slot.
//
// `versionedSource` follows the window's revision sequence so a save retires
// every card's old request before its pixmap can win. `finishDecode` releases
// the slot on a terminal status; on destruction the card retires itself even
// if it was still waiting in the queue.
Image {
  id: thumbnail

  required property var queue
  property url requestedSource
  readonly property url versionedSource: thumbnail.queue.versionedSource(
    String(thumbnail.requestedSource))
  property int decodePriority: 0
  property bool fadeIn: false
  // Keep the Qt source stable until this delegate's request owns the slot.
  property url _decodeSource

  // PreserveAspectCrop expands the decode request to cover the sourceSize
  // box. Keep the decode bounded and cover the clipped card at paint time.
  readonly property real coverScale: implicitWidth > 0 && implicitHeight > 0
    ? Math.max(parent.width / implicitWidth, parent.height / implicitHeight) : 0
  anchors.centerIn: parent
  width: implicitWidth * coverScale
  height: implicitHeight * coverScale
  fillMode: Image.Stretch
  asynchronous: true
  cache: true
  source: _decodeSource
  opacity: status === Image.Ready ? 1 : 0
  Behavior on opacity {
    enabled: thumbnail.fadeIn && thumbnail.queue.window.animOn
      && thumbnail.status === Image.Ready
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  // Photograph thumbnails come from the backend's libvips
  // shrink-on-load decoder (no full-resolution frontend decode, disk
  // cache shared across visits); video posters keep the FFmpeg lane
  // in MediaPlayerVideoCardPreview. Any backend failure falls back to
  // the Qt decode below, so a missing backend degrades, never blanks.
  function startDecode() {
    const wanted = String(thumbnail.requestedSource)
    const path = wanted !== "" ? thumbnail.queue.window.pathOf(wanted) : ""
    const backend = thumbnail.queue.backend
    if (backend !== null && backend !== undefined && path.startsWith("/")
        && !Meta.isMedia(path) && !Meta.isAudio(path)) {
      // Cards are ~104-200px on screen; the tall sourceSize boxes are
      // cover-crop headroom for Qt's decoder, not display resolution.
      // Cap the backend request at a 512 bucket (still 2x+ the card
      // at DPR 2) - generation cost scales with decoded pixels.
      const edge = Math.min(512, Math.max(thumbnail.sourceSize.width || 0,
                                          thumbnail.sourceSize.height || 0))
      backend.imageThumb(path, edge > 0 ? edge : 512, function(result) {
        if (String(thumbnail.requestedSource) !== wanted) return
        const file = String(result?.path ?? "")
        thumbnail._decodeSource = file !== ""
          ? thumbnail.queue.window.fileUrl(file) : thumbnail.versionedSource
        thumbnail.finishDecode()
      }, function() {
        if (String(thumbnail.requestedSource) !== wanted) return
        thumbnail._decodeSource = thumbnail.versionedSource
        thumbnail.finishDecode()
      })
      return
    }
    thumbnail._decodeSource = thumbnail.versionedSource
    // A pixmap-cache hit can be Ready in this turn.
    thumbnail.finishDecode()
  }

  function finishDecode() {
    if (thumbnail.queue.decodingThumbnail === thumbnail
        && (thumbnail.status === Image.Ready || thumbnail.status === Image.Error))
      thumbnail.queue.retireThumbnail(thumbnail)
  }

  onVersionedSourceChanged: {
    thumbnail._decodeSource = ""
    thumbnail.queue.queueThumbnail(thumbnail)
  }
  onStatusChanged: thumbnail.finishDecode()
  Component.onCompleted: thumbnail.queue.queueThumbnail(thumbnail)
  Component.onDestruction: thumbnail.queue.retireThumbnail(thumbnail)
}
