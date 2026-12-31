pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Qt.labs.folderlistmodel
import Vibranium.Common.Ui 1.0
import MediaPlayer 1.0

// One recent-folder card on the welcome shelf. Its listing runs only while
// the welcome page owns the screen so a shelf of folders cannot hold decoders
// while a picture is being viewed. The window owns the folder list and open
// verb; this card owns the fanned preview plate.
MediaPlayerWelcomePreviewCard {
  id: folderCard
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
  property var nameFilters
  property var syncPreviewPaths
  property var openFolder

  property var thumbnails
  property var welcome
  property var welcomePage
  property var folderShelf
  property var folderGrid

  shelfY: welcome.y + folderShelf.y + folderGrid.y
  layoutReady: welcome.positioned && folderShelf.positioned && folderGrid.positioned
  sessionActive: folderCard.windowSessionActive
  viewportY: welcomePage.contentY
  viewportHeight: welcomePage.height
  readonly property int cols: Math.min(4, folderCard.shelfCount)
  width: Math.min(folderCard.cardWidth,
    Math.floor((welcome.width - (cols - 1) * folderCard.cardGap) / cols))
  height: 104
  radius: RoundingPolicy.radius
  border.width: 1
  border.color: Ui.tint("foreground_0",
    folderMa.containsMouse ? 0.24 : 0.12)

  Rectangle {
    id: folderPlate

    anchors.fill: parent
    // Full-bleed, like the picture cards: the plate is the
    // card, so its corners follow the same rounding.
    radius: RoundingPolicy.radius
    color: Ui.tint("background_2", 0.90)
    clip: true

    // A folder is a place, not a file: its tile spreads the
    // first pictures inside it across the plate, leaning east
    // like a hand of prints. The listing is read only while
    // the welcome owns the screen, so a shelf of folders
    // cannot hold decoders while a picture is being viewed.
    FolderListModel {
      id: folderPreview

      folder: folderCard.previewRequested
        ? folderCard.fileUrl(folderCard.path) : ""
      nameFilters: folderCard.nameFilters()
      showDirs: false
      sortField: FolderListModel.Name

      function updatePreviewPaths() {
        if (folderCard.previewRequested && status !== FolderListModel.Ready) return
        const paths = []
        if (folderCard.previewRequested) {
          const previewCount = Math.min(5, folderPreview.count)
          for (let i = 0; i < previewCount; i++) {
            paths.push(String(folderPreview.get(i, "fileUrl")))
          }
        }
        folderCard.syncPreviewPaths(folderPreviewPaths, paths)
      }

      onFolderChanged: Qt.callLater(updatePreviewPaths)
      onStatusChanged: Qt.callLater(updatePreviewPaths)
      onCountChanged: Qt.callLater(updatePreviewPaths)
      onDataChanged: Qt.callLater(updatePreviewPaths)
    }

    ListModel { id: folderPreviewPaths }

    readonly property int previewCount: folderPreviewPaths.count
    // A shear keeps the strips full height and lets adjacent
    // sheets share the same slanted edge: the fan tiles the
    // plate instead of leaving the corner wedges a rotation
    // would. `previewSlant` is the overhang the end strips
    // need so the plate is covered at both edges.
    readonly property real previewSlant:
      Math.round(height * Math.tan(18 * Math.PI / 180))
    readonly property real previewFanW: width + 2 * previewSlant

    Item {
      id: folderPlateContent

      anchors.fill: parent
      clip: true
      // The fan is not layered: this layer rasterizes its
      // sheared slice geometry with 4x MSAA, so the diagonal
      // cuts are smooth. The same pass masks the full-bleed
      // previews back to the plate's rounded corners, which
      // Rectangle.clip alone cannot follow.
      layer.enabled: folderCard.previewVisible
        && folderPlate.previewCount > 0
      layer.smooth: true
      layer.samples: 4
      layer.effect: MultiEffect {
        maskEnabled: folderPlate.radius > 0
        maskSource: folderPlateMask
        maskThresholdMin: 0.5
        maskSpreadAtMin: 0.5
      }

      Item {
        id: previewFan

        x: -folderPlate.previewSlant
        y: 0
        width: folderPlate.previewFanW
        height: folderPlate.height
        visible: folderPlate.previewCount > 0
        // East, like a handful of prints spread in a hand.
        transform: Shear { xAngle: -18 }

        Repeater {
          model: folderPreviewPaths

          delegate: Rectangle {
            id: previewSlice

            required property int index
            required property string path
            // Equal shares of the full-size fan: two pictures
            // split the plate in two, five split it in five.
            width: previewFan.width / folderPlate.previewCount
            height: previewFan.height
            x: previewSlice.index * width
            color: Ui.solid("background_2")
            border.width: 1
            border.color: Ui.tint("background_0", 0.60)
            antialiasing: true
            clip: true

            MediaPlayerThumbnailImage {
              queue: folderCard.thumbnails
              requestedSource: folderCard.previewRequested ? previewSlice.path : ""
              decodePriority: folderCard.previewVisible ? 1 : 2
              sourceSize.width: 160
              sourceSize.height: 480
            }
          }
        }
      }

      // A folder without a readable picture still needs a
      // folder mark rather than an empty plate.
      Icon {
        anchors.centerIn: parent
        visible: folderPlate.previewCount === 0
        name: "file-folder"
        // Proportional to the card, so a narrow welcome
        // shrinks the glyph with the plate instead of leaving
        // a full-size folder in a small tile.
        size: Math.round(folderCard.width * 0.23)
        colorKey: "foreground_0"
        opacity: 0.62
      }

      // Hover tint above the previews, below the name foot,
      // matching the picture card.
      Rectangle {
        anchors.fill: parent
        anchors.bottomMargin: 22
        color: Ui.tint("foreground_0", 0.10)
        topLeftRadius: folderPlateContent.layer.enabled ? 0 : folderPlate.radius
        topRightRadius: topLeftRadius
        opacity: folderMa.containsMouse ? 1 : 0
        Behavior on opacity {
          enabled: folderCard.animOn
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }

      // One full-width strip at the foot, exactly like a
      // recent picture's name bar; the previews show through
      // behind it.
      Rectangle {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        height: 22
        color: Ui.tint("background_0", 0.66)
        bottomLeftRadius: folderPlateContent.layer.enabled ? 0 : folderPlate.radius
        bottomRightRadius: bottomLeftRadius

        Text {
          anchors.fill: parent
          anchors.leftMargin: 6
          anchors.rightMargin: 6
          text: folderCard.basename(folderCard.path) || folderCard.path
          color: Ui.tint("foreground_0", 0.92)
          font.pixelSize: Ui.fontS
          font.family: Ui.fontFamily
          elide: Text.ElideMiddle
          horizontalAlignment: Text.AlignHCenter
          verticalAlignment: Text.AlignVCenter
        }
      }
    }

    // The plate's rounded path, read only by the content
    // layer's mask above. Never painted itself.
    Rectangle {
      id: folderPlateMask

      anchors.fill: parent
      radius: folderPlate.radius
      color: "#000000"
      visible: false
      layer.enabled: folderPlateContent.layer.enabled && folderPlate.radius > 0
      layer.smooth: true
    }
  }

  // The card's own border is behind the full-bleed plate, so
  // repeat it above the previews to keep the frame.
  Rectangle {
    anchors.fill: parent
    radius: RoundingPolicy.radius
    color: "transparent"
    border.width: folderCard.border.width
    border.color: folderCard.border.color
    antialiasing: true
  }

  MouseArea {
    id: folderMa

    anchors.fill: parent
    hoverEnabled: true
    cursorShape: Qt.ArrowCursor
    onClicked: folderCard.openFolder(folderCard.path)
  }
}
