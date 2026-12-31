pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Vibranium.Common.Ui 1.0
import MediaPlayer 1.0

// One recent-media card on the welcome shelf. The window owns the path list,
// open verb and thumbnail queue; this card owns only its presentation and
// admits its preview when the welcome page is active and the card is visible.
MediaPlayerWelcomePreviewCard {
  id: recentCard
  // qmllint disable property-override

  property bool windowSessionActive
  required property string path
  property bool animOn
  property int shelfCount
  property int cardWidth
  property int cardGap
  property var fileUrl
  property var isMedia
  property var isAudio
  property var basename
  property var openPath

  property var thumbnails
  property var welcome
  property var welcomePage
  property var recentShelf
  property var recentGrid

  shelfY: welcome.y + recentShelf.y + recentGrid.y
  layoutReady: welcome.positioned && recentShelf.positioned && recentGrid.positioned
  sessionActive: recentCard.windowSessionActive
  viewportY: welcomePage.contentY
  viewportHeight: welcomePage.height
  readonly property int cols: Math.min(4, recentCard.shelfCount)
  width: Math.min(recentCard.cardWidth,
    Math.floor((welcome.width - (cols - 1) * recentCard.cardGap) / cols))
  height: 104
  radius: RoundingPolicy.radius
  // The preview fills the whole card now; the fill is only
  // the ground behind a transparent picture.
  color: Ui.tint("background_2", 0.90)
  border.width: 1
  border.color: Ui.tint("foreground_0",
    recentMa.containsMouse ? 0.30 : 0.12)
  clip: true

  // A Rectangle's clip is its bounding box, not its rounded
  // path. One mask over the picture and its name bar keeps
  // both inside the card's corners; a square theme has
  // nothing to mask and skips the offscreen pass.
  Item {
    id: recentContent

    anchors.fill: parent
    clip: true
    layer.enabled: recentCard.previewVisible && RoundingPolicy.radius > 0
    layer.smooth: true
    layer.effect: MultiEffect {
      maskEnabled: true
      maskSource: recentMask
      maskThresholdMin: 0.5
      maskSpreadAtMin: 0.5
    }

    MediaPlayerThumbnailImage {
      queue: recentCard.thumbnails
      requestedSource: recentCard.previewRequested && !recentCard.isMedia(recentCard.path)
        ? recentCard.fileUrl(recentCard.path) : ""
      decodePriority: recentCard.previewVisible ? 0 : 2
      fadeIn: true
      // Allow extra vertical detail for the center crop of
      // portraits while bounding the decoded raster.
      sourceSize.width: 320
      sourceSize.height: 960
    }

    MediaPlayerVideoCardPreview {
      id: recentVideo
      queue: recentCard.thumbnails
      path: recentCard.path
      requested: recentCard.previewRequested
    }

    Icon {
      anchors.centerIn: parent
      visible: recentVideo.active && !recentVideo.ready
      name: recentCard.isAudio(recentCard.path) ? "music" : "play"
      size: 28
    }

    // Hover is a tint on the picture, kept above it but below
    // the name bar so the label stays legible.
    Rectangle {
      anchors.fill: parent
      anchors.bottomMargin: 22
      color: Ui.tint("foreground_0", 0.10)
      opacity: recentMa.containsMouse ? 1 : 0
      Behavior on opacity {
        enabled: recentCard.animOn
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
    }

    // One full-width strip at the foot carries the name. The
    // picture runs to the card edge behind it, so the shelf
    // uses the whole card instead of a separate caption row.
    Rectangle {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 22
      color: Ui.tint("background_0", 0.66)
      bottomLeftRadius: recentContent.layer.enabled ? 0 : recentCard.radius
      bottomRightRadius: bottomLeftRadius

      Text {
        anchors.fill: parent
        anchors.leftMargin: 6
        anchors.rightMargin: 6
        text: recentCard.basename(recentCard.path)
        color: Ui.tint("foreground_0", 0.92)
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
        elide: Text.ElideMiddle
        horizontalAlignment: Text.AlignHCenter
        verticalAlignment: Text.AlignVCenter
      }
    }
  }

  // The shape the content is masked to: the card's own
  // corners, painted opaque for the mask to read and never
  // drawn itself. Its layer keeps the texture available.
  Rectangle {
    id: recentMask

    anchors.fill: parent
    radius: RoundingPolicy.radius
    color: "#000000"
    visible: false
    layer.enabled: recentContent.layer.enabled
    layer.smooth: true
  }

  // The card's border sits above the full-bleed picture, so
  // the frame still reads at the edge.
  Rectangle {
    anchors.fill: parent
    radius: RoundingPolicy.radius
    color: "transparent"
    border.width: recentCard.border.width
    border.color: recentCard.border.color
  }

  MouseArea {
    id: recentMa

    anchors.fill: parent
    hoverEnabled: true
    cursorShape: Qt.ArrowCursor
    onClicked: recentCard.openPath(recentCard.path)
  }
}
