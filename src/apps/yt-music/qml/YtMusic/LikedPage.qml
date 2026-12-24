pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Music 1.0

// Liked songs only: the rail's Liked tab lands here, kept
// apart from Library's collection shelves. Track rows play through
// the shared row paths; Play collects the loaded page's playable
// tracks (controller.playLiked), never a collection walker.
Item {
  id: root

  property YtMusicController controller: null

  readonly property var skeletonItem: likedSkeleton
  readonly property bool skeletonShown: likedSkeleton.visible
  readonly property var flickItem: likedList
  readonly property bool needsSignIn: root.controller !== null
    && !root.controller.accountAuthenticated

  // Details-mode state over the whole loaded liked list.
  property string sortColumn: ""
  property bool sortDescending: false
  property int selectedRow: -1
  readonly property var trackColumns: root.controller !== null
    ? root.controller.trackColumns(root.controller.likedTracks, root.width)
    : null
  readonly property var sortedTracks: root.controller !== null
    ? root.controller.sortTrackItems(root.controller.likedTracks,
        root.sortColumn, root.sortDescending)
    : []

  function toggleSort(column) {
    if (column === "index") {
      root.sortColumn = ""
      root.sortDescending = false
      return
    }
    if (root.sortColumn === column)
      root.sortDescending = !root.sortDescending
    else {
      root.sortColumn = column
      root.sortDescending = false
    }
  }

  Component.onCompleted: if (root.controller !== null) root.controller.loadLiked()

  Column {
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.leftMargin: 24
    anchors.topMargin: 16
    spacing: Ui.m
    visible: !root.needsSignIn
    opacity: root.controller !== null && root.controller.likedLoading
      && root.controller.likedTracks.length === 0 ? 0 : 1

    Row {
      spacing: Ui.m

      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: "Liked songs"
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: 40
        font.bold: true
      }
      Button {
        objectName: "likedPlayButton"
        readonly property bool alreadyUsed: root.controller !== null
          && root.controller.playActionUsed("library", "liked")
        focusRing: false
        anchors.verticalCenter: parent.verticalCenter
        width: implicitWidth
        variant: "primary"
        accentColor: Ui.solid(alreadyUsed ? "foreground_1" : "accent")
        label: alreadyUsed ? "Playing" : "Play all"
        icon: "play"
        enabled: root.controller !== null
        actionable: root.controller !== null
          && root.controller.likedTracks.length > 0
          && root.controller.canPlay
          && !root.controller.collectionLoading && !alreadyUsed
        onClicked: if (root.controller !== null) root.controller.playLiked()
      }
    }
  }

  WheelBoost {
    speed: 0.7
    scrollTarget: likedList
  }

  DetailsHeader {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.leftMargin: 24
    anchors.rightMargin: 24 + likedScrollBar.insetNeeded
    anchors.topMargin: 70
    ctrl: root.controller
    tracks: root.controller !== null ? root.controller.likedTracks : []
    opacity: root.controller !== null && root.controller.likedLoading
      && root.controller.likedTracks.length === 0 ? 0 : 1
    visible: !root.needsSignIn && root.controller !== null
      && root.controller.likedTracks.length > 0
    sortColumn: root.sortColumn
    sortDescending: root.sortDescending
    onSortRequested: column => root.toggleSort(column)
  }

  ListView {
    id: likedList

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.leftMargin: 24
    anchors.rightMargin: 24 + likedScrollBar.insetNeeded
    anchors.top: parent.top
    anchors.topMargin: 102
    anchors.bottomMargin: 24
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    cacheBuffer: 600
    visible: !root.needsSignIn
    opacity: root.controller !== null && root.controller.likedLoading
      && root.controller.likedTracks.length === 0 ? 0 : 1
    model: root.sortedTracks

    delegate: Item {
      id: likedRowWrap

      required property var modelData
      required property int index

      readonly property bool hiddenItem: root.controller !== null
        && root.controller.isItemHidden(likedRowWrap.modelData)

      width: parent ? parent.width : 0
      height: likedRowWrap.hiddenItem ? 0
        : (String(likedRowWrap.modelData.itemType ?? "") === "episode"
            || String(likedRowWrap.modelData.videoType ?? "") === "episode"
            ? 84 : likedRow.implicitHeight)
      visible: !likedRowWrap.hiddenItem
      clip: true
      opacity: likedRowWrap.hiddenItem ? 0 : 1

      TrackRow {
        id: likedRow

        anchors.fill: parent
        controller: root.controller
        index: likedRowWrap.index
        modelData: likedRowWrap.modelData
        siblings: root.controller !== null
          ? root.controller.visibleItems(root.sortedTracks) : root.sortedTracks
        detailsMode: true
        columns: root.trackColumns
        sortedActive: root.sortColumn !== ""
        originalIndex: root.controller !== null
          ? root.controller.likedTracks.indexOf(likedRowWrap.modelData)
          : likedRowWrap.index
        selected: root.selectedRow === likedRowWrap.index
        onSelectRequested: function(rowIndex) {
          root.selectedRow = rowIndex
        }
      }
    }
  }

  ScrollBar {
    id: likedScrollBar

    flickable: likedList
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
  }

  Column {
    id: likedSkeleton

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.leftMargin: 24
    anchors.rightMargin: 24
    anchors.topMargin: 102
    spacing: 0
    visible: root.controller !== null && root.controller.likedLoading
      && root.controller.likedTracks.length === 0 && !root.needsSignIn

    Repeater {
      model: 6

      delegate: TrackRowSkeleton {
        required property int index

        rowIndex: index
      }
    }
  }

  EmptyState {
    anchors.centerIn: parent
    visible: root.controller !== null && !root.controller.likedLoading
      && root.controller.likedTracks.length === 0 && !root.needsSignIn
    iconName: "music-track"
    text: "No liked songs yet"
  }

  Column {
    anchors.centerIn: parent
    spacing: Ui.m
    visible: root.needsSignIn

    EmptyState {
      anchors.horizontalCenter: parent.horizontalCenter
      iconName: "music-artist"
      text: "Sign in to see your liked songs"
    }
    Button {
      focusRing: false
      anchors.horizontalCenter: parent.horizontalCenter
      width: implicitWidth
      variant: "primary"
      label: "Sign in"
      onClicked: if (root.controller !== null) root.controller.openSettings()
    }
  }

  // Details header (inline, per page): cells mirror TrackRow's
  // details columns through the controller's shared width
  // contract, so header and rows align pixel-perfectly. "#" is
  // not a sort column — it restores the loaded order.
  // Page-local TrackRow-shaped skeleton (inline: the module's
  // public type list is contract-fixed). Fixed deterministic
  // widths by row index, pulsed SkeletonBars throughout.
  component TrackRowSkeleton: Item {
    id: skelRoot

    property int rowIndex: 0

    readonly property var _titleFracs: [0.42, 0.30, 0.52, 0.36]
    readonly property var _artistFracs: [0.28, 0.38, 0.22, 0.44]

    objectName: "trackRowSkeleton"
    width: parent ? parent.width : 0
    height: 52

    SkeletonBar {
      anchors.left: parent.left
      anchors.leftMargin: 8
      anchors.verticalCenter: parent.verticalCenter
      width: 14
      height: 10
      pulse: true
      pulseIndex: parent.rowIndex
      tint: 0.10
    }
    SkeletonBar {
      anchors.left: parent.left
      anchors.leftMargin: 48
      anchors.verticalCenter: parent.verticalCenter
      width: 40
      height: 40
      pulse: true
      pulseIndex: parent.rowIndex
    }
    Column {
      anchors.left: parent.left
      anchors.leftMargin: 100
      anchors.right: parent.right
      anchors.rightMargin: skelRoot.width > 900 ? 450 : 150
      anchors.verticalCenter: parent.verticalCenter
      spacing: 4

      SkeletonBar {
        width: parent.width * skelRoot._titleFracs[skelRoot.rowIndex % 4]
        height: 11
        pulse: true
        pulseIndex: skelRoot.rowIndex
      }
      SkeletonBar {
        width: parent.width * skelRoot._artistFracs[skelRoot.rowIndex % 4]
        height: 9
        pulse: true
        pulseIndex: skelRoot.rowIndex
        tint: 0.10
      }
    }
    // Details columns: album bar, then duration bar and the
    // outlined heart in the Liked column (skeleton only).
    SkeletonBar {
      anchors.right: parent.right
      anchors.rightMargin: 202
      anchors.verticalCenter: parent.verticalCenter
      visible: skelRoot.width > 900
      width: 110
      height: 10
      pulse: true
      pulseIndex: parent.rowIndex
      tint: 0.10
    }
    Icon {
      anchors.right: parent.right
      anchors.rightMargin: 62
      anchors.verticalCenter: parent.verticalCenter
      name: "heart"
      size: 14
      colorKey: "foreground_1"
      opacity: 0.35
    }
    SkeletonBar {
      anchors.right: parent.right
      anchors.rightMargin: 106
      anchors.verticalCenter: parent.verticalCenter
      visible: skelRoot.width > 900
      width: 72
      height: 10
      pulse: true
      pulseIndex: parent.rowIndex
      tint: 0.10
    }
    SkeletonBar {
      anchors.right: parent.right
      anchors.rightMargin: 8
      anchors.verticalCenter: parent.verticalCenter
      width: 36
      height: 10
      pulse: true
      pulseIndex: parent.rowIndex
      tint: 0.10
    }
  }
}
