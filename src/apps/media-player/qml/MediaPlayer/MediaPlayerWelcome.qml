pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import Vibranium.Common.Ui 1.0
import "MediaPlayerMeta.js" as Meta
import "../Vibranium/Common/Core/text/StringUtils.js" as SU

// The welcome page of the Media Player window: the drop invitation, the
// Open/Paste actions and the recent media and folder shelves. The holder owns
// the recent lists, the thumbnail queue, the folder/open verbs and the page
// fade; this item owns only the page's scrollable layout and its cards.
// `root.holder` supplies the state and actions so every binding stays live
// while the welcome fades out with the picture.
Item {
  id: root

  required property var holder

  anchors.fill: parent
  z: 2

Flickable {
  id: welcomePage

  // The welcome fades in place over the fading picture. It is a
  // Flickable so a short window can still reach the folder shelf
  // instead of clipping it at the bottom; when the content fits there
  // is nothing to scroll.
  x: 0
  y: 0
  width: parent.width
  height: parent.height
  contentWidth: width
  contentHeight: Math.max(height, welcome.height + 32)
  clip: true
  boundsBehavior: Flickable.StopAtBounds
  interactive: contentHeight > height
  opacity: root.holder.pageShift
  visible: !root.holder.hasFile || root.holder._homeTransition
  enabled: !root.holder.hasFile

  Column {
    id: welcome

    property bool positioned: false
    onPositioningComplete: positioned = true

    x: (parent.width - width) / 2
    y: Math.max(16, (parent.height - height) / 2)
    width: Math.min(parent.width - root.holder.welcomeGutter, root.holder.welcomeMaxW)
    spacing: 14

  // A clipboard can change while this screen is already up. Recheck
  // when the pointer reaches the actions rather than polling the clipboard
  // on a timer; moving toward Paste is exactly the moment its state
  // needs to be current.
  HoverHandler {
    onHoveredChanged: {
      if (hovered && !root.holder.hasFile) root.holder.refreshClipboard()
    }
  }

  Column {
    anchors.horizontalCenter: parent.horizontalCenter
    spacing: 4

    Text {
      anchors.horizontalCenter: parent.horizontalCenter
      text: "Drop an image, video or audio file here"
      color: Ui.solid("foreground_0")
      font.pixelSize: 18
      font.family: Ui.fontFamily
      font.weight: Font.DemiBold
    }
    Text {
      anchors.horizontalCenter: parent.horizontalCenter
      text: "or open one from your file manager"
      color: Ui.tint("foreground_0", 0.56)
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
    }
  }

  Row {
    anchors.horizontalCenter: parent.horizontalCenter
    spacing: 8

    MediaPlayerDialogButton {

      animOn: root.holder.animOn
      label: "Open"
      icon: "image"
      iconCycle: ["image", "file-video", "file-music"]
      enabled: !root.holder.pickBusy
      onClicked: root.holder.openImagePicker()
    }
    MediaPlayerDialogButton {
      animOn: root.holder.animOn
      label: "Open folder"
      icon: "file-folder"
      enabled: !root.holder.pickBusy
      onClicked: root.holder.openFolderPicker()
    }
    MediaPlayerDialogButton {
      animOn: root.holder.animOn
      label: "Paste"
      icon: "clipboard"
      enabled: root.holder.canPasteClipboard
      onClicked: root.holder.pasteClipboard()
    }
  }

  Column {
    id: recentShelf

    property bool positioned: false
    onPositioningComplete: positioned = true
    width: parent.width
    spacing: 8
    visible: root.holder.recentFiles.length > 0

    // The heading is a section rule, the way the menu's grouped
    // results are: the label ends where the hairline begins and the
    // line runs to the shelf's right edge.
    RowLayout {
      width: parent.width
      spacing: 8

      Text {
        Layout.alignment: Qt.AlignVCenter
        text: "RECENT MEDIA"
        color: Ui.tint("foreground_0", 0.45)
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
        font.weight: Font.DemiBold
        font.letterSpacing: 1.2
      }

      Divider {
        Layout.fillWidth: true
        Layout.alignment: Qt.AlignVCenter
        color: Ui.tint("foreground_0", 0.14)
      }
    }

    Grid {
      id: recentGrid

      property bool positioned: false
      onPositioningComplete: positioned = true
      anchors.horizontalCenter: parent.horizontalCenter
      columns: Math.min(4, Math.max(1, root.holder.recentFiles.length))
      rowSpacing: root.holder.welcomeCardGap
      columnSpacing: root.holder.welcomeCardGap

      Repeater {
        model: root.holder.recentModel
        // qmllint disable property-override
        delegate: MediaPlayerRecentMediaCard {
          shelfCount: root.holder.recentFiles.length
          thumbnails: root.holder.thumbnails
          animOn: root.holder.animOn
          sessionActive: root.holder._welcomeSessionActive
          windowSessionActive: root.holder._welcomeSessionActive
          cardWidth: root.holder.welcomeCardW
          cardGap: root.holder.welcomeCardGap
          fileUrl: root.holder.fileUrl
          isMedia: function(p) { return Meta.isMedia(p) }
          isAudio: function(p) { return Meta.isAudio(p) }
          basename: function(p) { return SU.basename(p) }
          openPath: root.holder.openPath
          welcome: welcome
          welcomePage: welcomePage
          recentShelf: recentShelf
          recentGrid: recentGrid
        }
        // qmllint enable property-override
      }
    }
  }

  Column {
    id: folderShelf

    property bool positioned: false
    onPositioningComplete: positioned = true
    width: parent.width
    spacing: 8
    visible: root.holder.recentFolders.length > 0

    RowLayout {
      width: parent.width
      spacing: 8

      Text {
        Layout.alignment: Qt.AlignVCenter
        text: "RECENT FOLDERS"
        color: Ui.tint("foreground_0", 0.45)
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
        font.weight: Font.DemiBold
        font.letterSpacing: 1.2
      }

      Divider {
        Layout.fillWidth: true
        Layout.alignment: Qt.AlignVCenter
        color: Ui.tint("foreground_0", 0.14)
      }
    }

    Grid {
      id: folderGrid

      property bool positioned: false
      onPositioningComplete: positioned = true
      anchors.horizontalCenter: parent.horizontalCenter
      columns: Math.min(4, Math.max(1, root.holder.recentFolders.length))
      rowSpacing: root.holder.welcomeCardGap
      columnSpacing: root.holder.welcomeCardGap

      Repeater {
        model: root.holder.recentFolderModel
        // qmllint disable property-override
        delegate: MediaPlayerRecentFolderCard {
          shelfCount: root.holder.recentFolders.length
          thumbnails: root.holder.thumbnails
          animOn: root.holder.animOn
          sessionActive: root.holder._welcomeSessionActive
          windowSessionActive: root.holder._welcomeSessionActive
          cardWidth: root.holder.welcomeCardW
          cardGap: root.holder.welcomeCardGap
          fileUrl: root.holder.fileUrl
          isMedia: function(p) { return Meta.isMedia(p) }
          isAudio: function(p) { return Meta.isAudio(p) }
          basename: function(p) { return SU.basename(p) }
          openFolder: root.holder.openFolder
          syncPreviewPaths: root.holder._syncPreviewPaths
          nameFilters: function() { return Meta.nameFilters() }
          welcome: welcome
          welcomePage: welcomePage
          folderShelf: folderShelf
          folderGrid: folderGrid
        }
        // qmllint enable property-override
      }
    }
  }
  }
}
}
