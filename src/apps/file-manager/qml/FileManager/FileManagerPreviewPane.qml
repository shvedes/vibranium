pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Io 1.0
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/text/FileUri.js" as FileUri

// The File Manager preview pane. The window owns selection, media state and
// compact reveal; the pane renders the selected entry and reports focus.
Rectangle {
  id: previewPane
  required property real previewWidth
  required property real previewLayoutWidth
  required property bool compactLayout
  required property real compactReveal
  required property var panelReveal
  required property var focusSelectedRow
  required property bool trashOpen
  required property bool focusTrashOpen
  required property bool settingsOpen
  required property bool thumbnailCacheBusy
  required property bool splitFocused
  required property int splitZoom
  required property int zoom
  required property bool previewGifEligible
  required property var hostWindow
  required property var mediaRows
  required property var isRemoteUri
  required property var iconOf
  required property var iconColorKey
  required property var modifiedLabel

  signal focusRequested()
  objectName: "fileManagerPreview"

  anchors.top: parent.top
  anchors.bottom: parent.bottom
  // The preview keeps its configured width, docked or revealed. Its
  // horizontal position follows the shared compact hover reveal: the
  // docked layout reserves previewLayoutWidth, and the compact overlay
  // slides the full panel in from the right without moving the listing.
  width: previewPane.previewWidth
  x: previewPane.panelReveal.panelX
  z: previewPane.compactLayout || previewPane.compactReveal > 0.001 ? 40 : 0
  visible: previewPane.previewLayoutWidth > 0.5
    || previewPane.panelReveal.reveal > 0.001
  clip: true
  color: Ui.solid("background_1")
  opacity: previewPane.compactLayout
    ? Math.max(previewPane.panelReveal.reveal,
      previewPane.previewLayoutWidth / Math.max(1, previewPane.previewWidth)) : 1
  TapHandler { onTapped: previewPane.focusRequested() }
  HoverHandler {
    id: previewPanelHover
    onHoveredChanged: previewPane.panelReveal.panelHovered = hovered
  }
  WheelHandler {
    enabled: previewPane.compactLayout && previewPane.panelReveal.overlayOpen
    onWheel: (wheel) => wheel.accepted = true
  }

  Column {
    anchors.fill: parent
    anchors.margins: Ui.m
    spacing: Ui.m

    Rectangle {
      id: previewFrame
      width: parent.width
      // Keep the last painted aspect while the next image or video
      // thumbnail loads. Falling back to the fixed default height in
      // between made the preview box jump on every switch.
      property real _lastAspect: 0
      height: {
        const ratio = previewImage.hasThumbnail && previewImage.implicitWidth > 0
          && previewImage.implicitHeight > 0
          ? previewImage.implicitHeight / previewImage.implicitWidth
          : previewFrame._lastAspect
        return ratio > 0
          ? Math.max(90, Math.min(260, previewFrame.width * ratio)) : 138
      }
      function _rememberAspect() {
        if (!previewImage.hasThumbnail || previewImage.implicitWidth <= 0
            || previewImage.implicitHeight <= 0) return
        previewFrame._lastAspect = previewImage.implicitHeight
          / previewImage.implicitWidth
      }
      radius: RoundingPolicy.radius
      color: Ui.solid("background_2")
      clip: true
      FileManagerThumbnail {
        id: previewImage
        objectName: "fileManagerPreviewThumbnail"
        anchors.fill: parent
        // Trash entries are not previewed: they are pending restores,
        // not files to browse or play.
        entry: previewPane.trashOpen ? null : previewPane.focusSelectedRow
        active: previewPane.visible
        paused: previewPane.settingsOpen || previewPane.thumbnailCacheBusy
        priority: 2
        zoom: previewPane.splitFocused ? previewPane.splitZoom : previewPane.zoom
        edge: 512
        fillMode: Image.PreserveAspectFit
        // One frame at a time: drop the previous raster immediately
        // so selecting another image never leaves the old one showing.
        retainWhileLoading: false
        // The animated GIF replaces the still once it is ready;
        // keeping both painted doubles the first frame behind
        // the movie.
        visible: previewGif.status !== Image.Ready
        onHasThumbnailChanged: previewFrame._rememberAspect()
        onImplicitWidthChanged: previewFrame._rememberAspect()
        onImplicitHeightChanged: previewFrame._rememberAspect()
      }
      // GIFs animate in place, like videos but with no transport
      // chrome: the thumbnail's first frame shows until the
      // animation is ready, and a decode failure falls back to it.
      AnimatedImage {
        id: previewGif

        objectName: "fileManagerPreviewGif"
        // AnimatedImage paints the movie at its natural size,
        // centred in the item, whatever the item size or
        // fillMode: filling the frame would leave a small GIF
        // floating over the thumbnail. Size it naturally and
        // scale the item to fit the frame instead.
        anchors.centerIn: parent
        width: implicitWidth
        height: implicitHeight
        transformOrigin: Item.Center
        scale: implicitWidth > 0 && implicitHeight > 0
          ? Math.min(parent.width / implicitWidth,
              parent.height / implicitHeight)
          : 1
        smooth: true
        // Width-only cap: a two-dimensional sourceSize forces
        // the movie to that exact box, squashing wide GIFs
        // into a square; one dimension keeps the aspect.
        sourceSize: Qt.size(768, 0)
        // Asynchronous and uncached, like the Media Player's
        // animated image: a full-size decode must not block the
        // GUI thread, and switching files must not retain a
        // full-resolution pixmap per GIF in the shared cache.
        asynchronous: true
        cache: false
        visible: status === Image.Ready
        playing: previewPane.previewGifEligible && previewPane.visible
          && !previewPane.settingsOpen && !previewPane.thumbnailCacheBusy
          && (previewPane.hostWindow?.visible ?? true)
        source: previewPane.previewGifEligible
          ? FileUri.toUri(String(previewPane.focusSelectedRow.path))
          : ""
      }
      Loader {
        id: previewVideoLoader
        objectName: "fileManagerPreviewVideo"
        anchors.fill: parent
        // The multimedia backend is created only for a local video
        // row in a visible preview pane. Leaving the row tears the
        // player down, so a stale decoder is never kept around.
        active: previewPane.visible && !previewPane.settingsOpen
          && !previewPane.thumbnailCacheBusy && !previewPane.trashOpen
          && (previewPane.hostWindow?.visible ?? true)
          && previewPane.focusSelectedRow !== null
          && String(previewPane.focusSelectedRow.kind ?? "") === "video"
          && String(previewPane.focusSelectedRow.path ?? "").startsWith("/")
          && !previewPane.isRemoteUri(previewPane.focusSelectedRow.path)
        sourceComponent: FileManagerPreviewVideo {
          entry: previewPane.focusSelectedRow
        }
      }
      Icon {
        anchors.centerIn: parent
        visible: previewImage.showPlaceholder
          && !(previewVideoLoader.item?.hasVideo ?? false)
          && previewGif.status !== Image.Ready
        size: 48
        name: previewPane.focusSelectedRow !== null
          ? previewPane.iconOf(previewPane.focusSelectedRow) : "file"
        colorKey: previewPane.iconColorKey(previewPane.focusSelectedRow)
      }
    }

    ScrollLabel {
      objectName: "fileManagerPreviewName"
      visible: previewPane.focusSelectedRow !== null
      width: parent.width
      height: implicitHeight
      text: previewPane.focusSelectedRow !== null
        ? previewPane.focusSelectedRow.name : ""
      color: Ui.solid("foreground_0")
      fontSize: Ui.fontM
      fontBold: true
      // No elision in the preview title: it either fits whole,
      // or the marquee travels to reveal the rest. Resizing the
      // pane re-measures live — widening past the natural width
      // parks the marquee, narrowing restarts it from the head.
      idleElide: Text.ElideNone
      opticalCenter: false
      startPauseMs: 900
      textFormat: Text.PlainText
    }

    Text {
      objectName: "fileManagerPreviewPlaceholder"
      visible: previewPane.focusSelectedRow === null
      width: parent.width
      text: "Select a file or a folder to see its detailed information."
      color: Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      wrapMode: Text.WordWrap
      textFormat: Text.PlainText
    }

    Text {
      width: parent.width
      visible: previewPane.focusSelectedRow !== null
      text: {
        const row = previewPane.focusSelectedRow
        if (row === null) return ""
        const size = row.isDir ? "Folder" : FilePickerModel.formatSize(row.size)
        const modified = previewPane.modifiedLabel(row.modified)
        return size + (modified !== "" ? "  -  " + modified : "")
      }
      color: Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }

    Text {
      width: parent.width
      visible: previewPane.focusSelectedRow !== null
      text: previewPane.focusSelectedRow !== null ? previewPane.focusSelectedRow.typeLabel : ""
      color: Ui.tint("foreground_1", 0.6)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      textFormat: Text.PlainText
    }

    Text {
      width: parent.width
      visible: previewPane.focusTrashOpen && previewPane.focusSelectedRow !== null
      text: previewPane.focusSelectedRow !== null
        ? "From: " + String(previewPane.focusSelectedRow.originalPath ?? "") : ""
      color: Ui.tint("foreground_1", 0.5)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideMiddle
      textFormat: Text.PlainText
    }

    Text {
      width: parent.width
      visible: previewPane.focusSelectedRow !== null
        && previewPane.focusSelectedRow.isSymlink === true
      text: "-> " + (previewPane.focusSelectedRow !== null
        ? previewPane.focusSelectedRow.target : "")
      color: Ui.tint("accent", 0.9)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideMiddle
      textFormat: Text.PlainText
    }

    Divider { width: parent.width; visible: previewPane.mediaRows.length > 0 }

    Column {
      width: parent.width
      visible: previewPane.mediaRows.length > 0
      spacing: 3

      Repeater {
        model: previewPane.mediaRows

        delegate: Item {
          id: mediaRow
          required property var modelData
          width: parent.width
          height: 17

          // Only the hovered row travels; leaving it glides the
          // value back to its head instead of snapping.
          HoverHandler { id: mediaRowHover }

          Icon {
            width: 12
            height: 12
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            size: 12
            name: mediaRow.modelData.icon
            colorKey: "foreground_1"
          }
          Text {
            id: mediaRowLabel

            anchors.left: parent.left
            anchors.leftMargin: 20
            anchors.verticalCenter: parent.verticalCenter
            text: mediaRow.modelData.label + ": "
            color: Ui.tint("foreground_1", 0.68)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            textFormat: Text.PlainText
          }
          ScrollLabel {
            anchors.left: mediaRowLabel.right
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            height: implicitHeight
            // Long values travel on hover only (one row at a
            // time, at its own pace); un-hovering glides the
            // value back to its head. Parked, the value keeps
            // the ordinary right elide so overflow reads at a
            // glance.
            scrolling: mediaRowHover.hovered
            returnOnGateClose: true
            idleElide: Text.ElideRight
            text: mediaRow.modelData.value
            color: Ui.tint("foreground_1", 0.68)
            fontSize: Ui.fontXs
            fontBold: false
            opticalCenter: false
            textFormat: Text.PlainText
          }
        }
      }
    }
  }
}
