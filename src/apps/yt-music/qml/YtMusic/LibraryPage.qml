pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Music 1.0

// Library / history: the signed-in account's pages over the
// controller's gated browse state. While signed out the page shows
// only the sign-in prompt and issues no browse request (the
// controller's loadLibrary gates at the source); once verified it
// renders sections like the detail page — track rows play through
// the row's own paths, cards open the detail page. Liked Play All
// collects the loaded page's playable tracks (controller.playLibrary)
// rather than playCollection{VLLM} — see the controller note: the
// backend collection walker for that browse id is unverified.
Item {
  id: root

  property YtMusicController controller: null

  readonly property bool needsSignIn: root.controller !== null
    && root.controller.libraryNeedsSignIn

  readonly property var skeletonItem: null
  readonly property var flickItem: flick
  readonly property bool skeletonShown: root.controller !== null
    && root.controller.libraryLoading

  Component.onCompleted: if (root.controller !== null) root.controller.loadLibrary()

  // Playlists auto-load: while the segment's end is on screen its
  // remaining tiles load in place (no point showing a Load more
  // tile for content that already fits); the tile only appears
  // once the segment end sits below the fold. The count guard
  // stops the loop if a fetch appends nothing.
  property var _playlistsSegCol: null
  property int _playlistsAutoCount: -1

  function _maybeLoadMorePlaylists() {
    const seg = root._playlistsSegCol
    const c = root.controller
    if (seg === null || seg === undefined || c === null || root.needsSignIn)
      return
    if (c.librarySegContinuation("playlists") === ""
        || c.librarySegAppending("playlists")
        || c.librarySegLoading("playlists")) return
    if (flick.height <= 0) return
    const bottom = seg.mapToItem(flick, 0, seg.height).y
    if (bottom > flick.contentY + flick.height + 1) return
    let count = 0
    const secs = c.librarySegSections("playlists")
    for (let i = 0; i < secs.length; i++)
      count += (secs[i].items ?? []).length
    if (count === root._playlistsAutoCount) return
    root._playlistsAutoCount = count
    c.loadMoreLibrarySegment("playlists")
  }

  Flickable {
    id: flick

    anchors.fill: parent
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: libraryColumn.implicitHeight + 32
    visible: !root.needsSignIn
    onContentYChanged: root._maybeLoadMorePlaylists()
    onContentHeightChanged: root._maybeLoadMorePlaylists()
    onHeightChanged: root._maybeLoadMorePlaylists()

    Column {
      id: libraryColumn

      x: 24
      y: 16
      width: parent.width - 48
      spacing: 20

      // Dynamic library page: every segment as its own section
      // (heading + cards or details rows), like the All search
      // results — no segment switcher.
      Repeater {
        model: root.controller !== null ? root.controller._librarySegments : []

        delegate: Column {
          id: segCol

          required property var modelData
          required property int index

          width: parent ? parent.width : 0
          spacing: Ui.m

          readonly property string segmentId: String(segCol.modelData ?? "")
          readonly property var segSections: root.controller !== null
            ? root.controller.librarySegSections(segCol.segmentId) : []
          readonly property bool segEmpty: {
            for (let i = 0; i < segCol.segSections.length; i++) {
              const items = segCol.segSections[i].items ?? []
              if (items.length > 0) return false
            }
            return true
          }
          // Playlists only: segment end already on screen (its
          // Load more tile auto-loads instead of showing).
          readonly property bool playlistsEndVisible: segCol.segmentId === "playlists"
            && flick.height > 0
            && segCol.mapToItem(flick, 0, segCol.height).y
              <= flick.contentY + flick.height + 1

          Component.onCompleted: {
            if (segCol.segmentId === "playlists")
              root._playlistsSegCol = segCol
          }
          onImplicitHeightChanged: {
            if (segCol.segmentId === "playlists")
              root._maybeLoadMorePlaylists()
          }

          Item {
            width: parent.width
            height: 14
          }
          Text {
            visible: root.controller !== null
              && root.controller.librarySegTitle(segCol.segmentId) !== ""
            width: parent.width
            text: root.controller !== null
              ? root.controller.librarySegTitle(segCol.segmentId) : ""
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: 34
            font.bold: true
            elide: Text.ElideRight
            maximumLineCount: 1
          }

          Column {
            width: parent.width
            spacing: 0
            visible: root.controller !== null
              && root.controller.librarySegLoading(segCol.segmentId)
              && segCol.segSections.length === 0
              && segCol.segmentId === "history"

            Repeater {
              model: 6

              delegate: TrackRowSkeleton {
                required property int index

                rowIndex: index
              }
            }
          }
          Flow {
            width: parent.width
            spacing: 14
            visible: root.controller !== null
              && root.controller.librarySegLoading(segCol.segmentId)
              && segCol.segSections.length === 0
              && segCol.segmentId !== "history"

            Repeater {
              model: 6

              delegate: MediaCardSkeleton {
                required property int index

                cardIndex: index
                cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
              }
            }
          }

          Repeater {
            model: segCol.segSections

            delegate: Column {
              id: sectionCol

          required property var modelData
          required property int index

          width: parent ? parent.width : 0
          spacing: Ui.m
          // Hidden while this segment's skeleton shows; swaps in
          // instantly with the data (a page-level opacity animation
          // re-renders the whole subtree per frame - the swap hitch).
          // Appends never touch the initial-loading flag.
          opacity: root.controller !== null
            && root.controller.librarySegLoading(segCol.segmentId)
            && segCol.segSections.length === 0 ? 0 : 1

          readonly property var sectionItems: modelData.items ?? []
          readonly property var sectionTracks: {
            const out = []
            for (let i = 0; i < sectionCol.sectionItems.length; i++) {
              if (String(sectionCol.sectionItems[i].kind ?? "track") === "track")
                out.push(sectionCol.sectionItems[i])
            }
            return out
          }
          readonly property var sectionCards: {
            const out = []
            for (let i = 0; i < sectionCol.sectionItems.length; i++) {
              if (String(sectionCol.sectionItems[i].kind ?? "track") !== "track")
                out.push(sectionCol.sectionItems[i])
            }
            return out
          }
          // Details mode applies to Library track lists (History);
          // the card segments keep their shelves unchanged.
          readonly property bool detailsHere: segCol.segmentId === "history"
          readonly property bool hasCardFlow: sectionCol.sectionCards.length > 0
            || segCol.segmentId === "playlists"
          property string sortColumn: ""
          property bool sortDescending: false
          property int selectedRow: -1
          readonly property var trackColumns: root.controller !== null
            ? root.controller.trackColumns(sectionCol.sectionTracks,
                sectionCol.width) : null
          readonly property var sortedTracks: root.controller !== null
            ? root.controller.sortTrackItems(sectionCol.sectionTracks,
                sectionCol.sortColumn, sectionCol.sortDescending)
            : sectionCol.sectionTracks
          readonly property var displayTracks: sectionCol.detailsHere
            ? sectionCol.sortedTracks : sectionCol.sectionTracks
          readonly property var visibleTrackSiblings: root.controller !== null
            ? root.controller.visibleItems(sectionCol.displayTracks) : sectionCol.displayTracks
          readonly property bool allHidden: root.controller !== null
            && root.controller.allItemsHidden(sectionCol.sectionItems)
          property bool _collapseDone: false
          onAllHiddenChanged: if (!sectionCol.allHidden)
            sectionCol._collapseDone = false
          onImplicitHeightChanged: if (sectionCol.allHidden
              && sectionCol.implicitHeight <= 120)
            sectionCol._collapseDone = true

          visible: !sectionCol.allHidden || !sectionCol._collapseDone

          function toggleSort(column) {
            if (column === "index") {
              sectionCol.sortColumn = ""
              sectionCol.sortDescending = false
              return
            }
            if (sectionCol.sortColumn === column)
              sectionCol.sortDescending = !sectionCol.sortDescending
            else {
              sectionCol.sortColumn = column
              sectionCol.sortDescending = false
            }
          }

          Item {
            width: parent.width
            height: 14
          }
          SectionHeading {
            id: heading

            title: String(sectionCol.modelData.title ?? "")
            // List sections (History track rows) keep the See-all
            // button beside the title; card shelves end in the
            // Show-all tile instead.
            more: sectionCol.hasCardFlow
              ? null : (sectionCol.modelData.more ?? null)
            onSeeAll: function(more, title) {
              if (root.controller !== null)
                root.controller.openItem({
                  kind: String(more.kind ?? "page"),
                  id: String(more.id ?? ""),
                  params: String(more.params ?? ""),
                  title: title })
            }
          }

          BrowseCardFlow {
            id: cardFlow

            controller: root.controller
            viewport: flick
            cards: sectionCol.sectionCards
            visible: sectionCol.hasCardFlow
            width: parent.width
            spacing: 14

            // Playlists always end in their create tile (the
            // empty-section action folded into the flow); inert
            // with the sign-in reason when a write cannot go out.
            LoadMoreCard {
              objectName: "createPlaylistTile"
              // Gated on the createPlaylist action for the
              // playlists segment header (info.actions +
              // snapshot availability) — the same predicate the
              // popup's submit uses.
              visible: segCol.segmentId === "playlists"
                && root.controller !== null
                && !root.controller.librarySegLoading(segCol.segmentId)
                && root.controller.hasPageAction(
                    root.controller.librarySegPage("playlists")?.info,
                    "createPlaylist")
              label: "Create Playlist"
              iconName: "plus"
              cardWidth: cardFlow.tileWidth
              loading: root.controller !== null && root.controller.librarySaveBusy
              unavailable: root.controller === null
                || !root.controller.backendReady
              disabledTip: root.controller === null ? ""
                : !root.controller.backendReady ? "Backend unavailable" : ""
              onClicked: createPopup.open()
            }

            // Card segments load more as a card in the flow;
            // History (details list) keeps the footer button.
            LoadMoreCard {
              cardWidth: cardFlow.tileWidth
              visible: !sectionCol.detailsHere && root.controller !== null
                && sectionCol.index === segCol.segSections.length - 1
                && !root.controller.librarySegAppending(segCol.segmentId)
                && root.controller.librarySegContinuation(segCol.segmentId) !== ""
                && !segCol.playlistsEndVisible
              onClicked: if (root.controller !== null)
                root.controller.loadMoreLibrarySegment(segCol.segmentId)
            }
          }

          DetailsHeader {
            width: parent.width
            ctrl: root.controller
            tracks: sectionCol.sectionTracks
            visible: sectionCol.detailsHere
              && sectionCol.sectionTracks.length > 0
            sortColumn: sectionCol.sortColumn
            sortDescending: sectionCol.sortDescending
            onSortRequested: column => sectionCol.toggleSort(column)
          }

          Column {
            id: trackColumn

            visible: sectionCol.displayTracks.length > 0
            width: parent.width
            spacing: 0
            readonly property real topInContent: {
              const content = flick.contentItem
              let offset = 0
              for (let item = trackColumn; item !== null && item !== content; item = item.parent)
                offset += item.y
              return offset
            }
            readonly property real viewportTop: flick.contentY - trackColumn.topInContent
            property bool positioned: false
            onPositioningComplete: positioned = true

            Repeater {
              model: sectionCol.displayTracks
              onModelChanged: trackColumn.positioned = false

              delegate: Item {
                id: trackSlot

                required property var modelData
                required property int index

                readonly property bool hiddenItem: root.controller !== null
                  && root.controller.isItemHidden(trackSlot.modelData)

                width: parent ? parent.width : 0
                height: trackSlot.hiddenItem ? 0
                  : (String(trackSlot.modelData.itemType ?? "") === "episode"
                      || String(trackSlot.modelData.videoType ?? "") === "episode"
                      ? 84 : 52)
                visible: !trackSlot.hiddenItem
                clip: true
                opacity: trackSlot.hiddenItem ? 0 : 1

                Loader {
                  anchors.fill: parent
                  active: trackColumn.positioned && !trackSlot.hiddenItem
                    && trackSlot.y + trackSlot.height >= trackColumn.viewportTop - 240
                    && trackSlot.y <= trackColumn.viewportTop + flick.height + 240

                  sourceComponent: TrackRow {
                    controller: root.controller
                    siblings: sectionCol.visibleTrackSiblings
                    modelData: trackSlot.modelData
                    index: trackSlot.index
                    detailsMode: sectionCol.detailsHere
                    columns: sectionCol.trackColumns
                    sortedActive: sectionCol.sortColumn !== ""
                    originalIndex: sectionCol.sectionTracks.indexOf(trackSlot.modelData)
                    selected: sectionCol.detailsHere
                      && sectionCol.selectedRow === trackSlot.index
                    onSelectRequested: function(rowIndex) {
                      sectionCol.selectedRow = rowIndex
                    }
                  }
                }
              }
            }
          }

          BrowseMoreCard {
            parent: cardFlow
            tileWidth: cardFlow.tileWidth
            controller: root.controller
            target: sectionCol.hasCardFlow
              ? (sectionCol.modelData.more ?? null) : null
            sectionTitle: heading.title
            shelfHidden: sectionCol.allHidden
          }
        }
        }

          // Empty segment: an action card instead of a bare heading.
          // (Playlists keep their in-flow create tile instead.)
          LoadMoreCard {
            cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
            visible: root.controller !== null
              && segCol.segmentId !== "playlists"
              && !root.controller.librarySegLoading(segCol.segmentId)
              && root.controller.librarySegPage(segCol.segmentId) !== null
              && segCol.segEmpty
            label: segCol.segmentId === "albums" ? "Explore albums"
              : segCol.segmentId === "artists" ? "Explore artists"
              : segCol.segmentId === "podcasts" ? "Explore podcasts"
              : segCol.segmentId === "channels" ? "Explore channels"
              : "Start listening"
            iconName: segCol.segmentId === "history" ? "play" : "search"
            onClicked: {
              if (root.controller === null) return
              if (segCol.segmentId === "albums") {
                root.controller.setSearchType("albums")
                root.controller.setPage("search")
              } else if (segCol.segmentId === "artists") {
                root.controller.setSearchType("artists")
                root.controller.setPage("search")
              } else if (segCol.segmentId === "podcasts") {
                root.controller.setSearchType("podcasts")
                root.controller.setPage("search")
              } else {
                root.controller.setPage("home")
              }
            }
          }

          Button {
            focusRing: false
            width: implicitWidth
            label: "Load more"
            visible: segCol.segmentId === "history"
              && root.controller !== null
              && !root.controller.librarySegAppending(segCol.segmentId)
              && root.controller.librarySegContinuation(segCol.segmentId) !== ""
            onClicked: if (root.controller !== null)
              root.controller.loadMoreLibrarySegment(segCol.segmentId)
          }
        }
      }

      EmptyState {
        anchors.horizontalCenter: parent.horizontalCenter
        visible: root.controller !== null && root.controller.libraryEmpty
        iconName: "music"
        text: "Nothing here yet"
      }
    }
  }

  WheelBoost {
    speed: 0.7
    scrollTarget: flick
  }

  ScrollBar {
    id: libraryScrollBar

    flickable: flick
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
  }

  // Signed-out state: no browse was issued to get here (the
  // controller gates the request itself); the way in is Settings.
  Column {
    anchors.centerIn: parent
    spacing: Ui.m
    visible: root.needsSignIn

    EmptyState {
      anchors.horizontalCenter: parent.horizontalCenter
      iconName: "music-artist"
      text: "Sign in to see your library"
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

  // Create-playlist popup, opened from the Playlists tile: the
  // file-manager dialog treatment, over the whole page.
  CreatePlaylistPopup {
    id: createPopup

    anchors.fill: parent
    z: 10
    controller: root.controller
  }

  // Details header (inline, per page): cells mirror TrackRow's
  // details columns through the controller's shared width
  // contract, so header and rows align pixel-perfectly. "#" is
  // not a sort column — it restores the loaded order.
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

  component MediaCardSkeleton: Item {
    property int cardIndex: 0
    property int cardWidth: 168

    readonly property var _titleFracs: [0.72, 0.55, 0.84, 0.62]

    objectName: "mediaCardSkeleton"
    width: cardWidth
    height: cardWidth

    SkeletonBar {
      width: parent.cardWidth
      height: parent.cardWidth
      pulse: true
      pulseIndex: parent.cardIndex
    }
    SkeletonBar {
      x: 8
      y: parent.cardWidth - 36
      width: (parent.cardWidth - 16) * parent._titleFracs[parent.cardIndex % 4]
      height: 11
      pulse: true
      pulseIndex: parent.cardIndex
    }
    SkeletonBar {
      x: 8
      y: parent.cardWidth - 18
      width: parent.cardWidth * 96 / 168
      height: 9
      pulse: true
      pulseIndex: parent.cardIndex
      tint: 0.10
    }
  }
}
