pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0
import "BrowseSections.js" as BrowseSections

// Explore landing (FEmusic_explore): titled shelves in backend
// order, section "more" targets opening generic pages. When the
// landing reply links none of the canonical destinations, a
// fallback shortcuts row offers Charts / New releases / Moods &
// genres directly instead of duplicating links the page has.
Item {
  id: root

  property YtMusicController controller: null

  readonly property var skeletonItem: exploreSkeleton
  readonly property bool skeletonShown: exploreSkeleton.visible
  readonly property var shortcutsItem: shortcutsRow

  Component.onCompleted: {
    flick.contentY = 0
    if (root.controller !== null && !root.controller.exploreLoaded
        && !root.controller.exploreLoading)
      root.controller.loadExplore()
  }

  readonly property var flickItem: flick
  readonly property var sections: BrowseSections.exploreSections(
    root.controller !== null ? root.controller.exploreSections : [])

  Flickable {
    id: flick

    anchors.fill: parent
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: exploreColumn.implicitHeight + 32

    Column {
      id: exploreColumn

      x: 24
      y: 16
      width: parent.width - 48
      spacing: 20

      // No page title: the landing opens straight on its first
      // section, like the other browse pages' shelves.

      // Fallback shortcuts: only when the landing reply linked
      // none of the canonical destinations itself.
      Flow {
        id: shortcutsRow

        width: parent.width
        spacing: 14
        visible: root.controller !== null && root.controller.exploreLoaded
          && !root.controller.exploreLinksCanonical

        MediaCard {
          controller: root.controller
          cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
          modelData: ({ kind: "page", id: "FEmusic_charts", title: "Charts" })
        }
        MediaCard {
          controller: root.controller
          cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
          modelData: ({ kind: "page", id: "FEmusic_new_releases",
            title: "New releases" })
        }
        MediaCard {
          controller: root.controller
          cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
          modelData: ({ kind: "page", id: "FEmusic_moods_and_genres",
            title: "Moods & genres" })
        }
      }

      Column {
        id: exploreSkeleton

        width: parent.width
        spacing: 20
        visible: root.controller !== null && root.controller.exploreLoading
          && root.controller.exploreSections.length === 0

        SkeletonBar {
          width: 150
          height: 16
          pulse: true
          pulseIndex: 0
        }
        Flow {
          width: parent.width
          spacing: 14

          Repeater {
            model: 4

            delegate: MediaCardSkeleton {
              required property int index

              cardIndex: index
              cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
            }
          }
        }
        Repeater {
          model: 3

          delegate: TrackRowSkeleton {
            required property int index

            rowIndex: index
          }
        }
      }

      Repeater {
        model: root.sections
        opacity: root.controller !== null && root.controller.exploreLoading
          && root.controller.exploreSections.length === 0 ? 0 : 1

        delegate: Column {
          id: sectionCol

          required property var modelData
          required property int index

          width: parent ? parent.width : 0
          spacing: Ui.m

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
          readonly property var sectionMore: modelData.more ?? null
          readonly property bool allHidden: root.controller !== null
            && root.controller.allItemsHidden(sectionCol.sectionItems)
          property bool _collapseDone: false
          onAllHiddenChanged: if (!sectionCol.allHidden)
            sectionCol._collapseDone = false
          onImplicitHeightChanged: if (sectionCol.allHidden
              && sectionCol.implicitHeight <= 120)
            sectionCol._collapseDone = true

          visible: !sectionCol.allHidden || !sectionCol._collapseDone

          Item {
            width: parent.width
            height: 14
          }
          SectionHeading {
            id: heading

            title: String(sectionCol.modelData.title ?? "")
            // List sections keep the See-all button beside the
            // title; card and nav-tile shelves end in the
            // Show-all tile instead.
            more: sectionCol.sectionCards.length === 0
              ? sectionCol.sectionMore : null
            onSeeAll: function(more, title) { root._openMore(more, title) }
          }

          Flow {
            id: cardFlow

            visible: sectionCol.sectionCards.length > 0
            width: parent.width
            spacing: 14

            Repeater {
              model: sectionCol.sectionCards

              delegate: Item {
                id: cardSlot

                required property var modelData
                required property int index

                // Navigation tiles (Charts/New releases/Moods) carry
                // no artwork in the response: render them as wide
                // labeled tiles, not square placeholder cards.
                readonly property bool isNavTile: String(cardSlot.modelData.kind ?? "") === "page"
                  && String(cardSlot.modelData.artworkUrl ?? "") === ""
                readonly property bool hiddenItem: !cardSlot.isNavTile
                  && root.controller !== null
                  && root.controller.isItemHidden(cardSlot.modelData)
                property bool _fadeDone: false
                onHiddenItemChanged: if (!cardSlot.hiddenItem)
                  cardSlot._fadeDone = false
                onOpacityChanged: if (cardSlot.hiddenItem
                    && cardSlot.opacity <= 0.01)
                  cardSlot._fadeDone = true

                width: cardSlot.isNavTile ? Math.min(300, parent.width)
                  : (root.controller !== null
                    ? root.controller.cardWidthForWidth(parent.width) : 168)
                // Fade out at full size, then leave the flow in
                // one step (no sliding collapse).
                height: cardSlot.isNavTile ? 72 : 168
                visible: !cardSlot.hiddenItem || !cardSlot._fadeDone
                clip: true
                opacity: cardSlot.hiddenItem ? 0 : 1

                property bool _collapseReady: false
                Component.onCompleted: cardSlot._collapseReady = true
                Behavior on opacity {
                  enabled: MotionPolicy.enabled && cardSlot._collapseReady
                  NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                }

                MediaCard {
                  anchors.fill: parent
                  visible: !cardSlot.isNavTile
                  cardWidth: cardSlot.width
                  controller: root.controller
                  modelData: cardSlot.modelData
                  siblings: sectionCol.sectionCards
                }
                NavTile {
                  anchors.fill: parent
                  visible: cardSlot.isNavTile
                  item: cardSlot.modelData
                  controller: root.controller
                }
              }
            }
          }

          BrowseTrackList {
            viewport: flick
            width: parent.width
            controller: root.controller
            tracks: sectionCol.sectionTracks
            metadata: root.controller?.trackListMetadata ?? null
          }

          BrowseMoreCard {
            id: moreCard

            parent: cardFlow
            controller: root.controller
            target: sectionCol.sectionCards.length > 0
              ? sectionCol.sectionMore : null
            sectionTitle: heading.title
            shelfHidden: sectionCol.allHidden
            compact: sectionCol.sectionCards.length > 0
              && sectionCol.sectionCards.every(item =>
                String(item.kind ?? "") === "page" && String(item.artworkUrl ?? "") === "")
            height: moreCard.compact ? 72 : 168
          }
        }
      }

      EmptyState {
        anchors.horizontalCenter: parent.horizontalCenter
        visible: root.controller !== null && root.controller.exploreLoaded
          && !root.controller.exploreLoading
          && root.controller.exploreSections.length === 0
        iconName: "globe"
        text: "Nothing here yet"
      }
    }
  }

  WheelBoost {
    speed: 0.7
    scrollTarget: flick
  }

  ScrollBar {
    id: exploreScrollBar

    flickable: flick
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
  }

  function _openMore(more, title) {
    if (root.controller === null || more === null || more === undefined) return
    if (String(more.kind ?? "page") === "playlist")
      root.controller.openItem({ kind: "playlist", id: String(more.id ?? ""),
        title: title })
    else
      root.controller.openPage({ kind: "page", id: String(more.id ?? ""),
        params: String(more.params ?? ""), title: title })
  }

  // Page-local content-shaped skeletons (inline: the module's
  // public type list is contract-fixed). Fixed deterministic
  // widths by row/card index, pulsed SkeletonBars throughout.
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
      anchors.rightMargin: 64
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

  // Wide labeled tile for artwork-less navigation destinations
  // (Charts / New releases / Moods & genres entries).
  component NavTile: Rectangle {
    id: navTile

    property var item: ({})
    property YtMusicController controller: null

    readonly property color tileColor: {
      const c = String(navTile.item.tileColor ?? "")
      return c !== "" ? c : "transparent"
    }
    readonly property color tileFill: tileColor.a > 0
      ? Qt.tint(Ui.solid("background_2"),
          Qt.rgba(tileColor.r, tileColor.g, tileColor.b, 0.38))
      : Ui.solid("background_2")
    readonly property bool tileLit: tileColor.a > 0
      && (0.2126 * tileFill.r + 0.7152 * tileFill.g + 0.0722 * tileFill.b) > 0.55

    radius: RoundingPolicy.radius
    // Hover elevation: the fill lightens slightly toward the
    // foreground ink while hovered, faded per motion policy (the
    // border brightens on the same clock, already below).
    color: Qt.tint(navTile.tileFill,
      Qt.rgba(Ui.solid("foreground_0").r, Ui.solid("foreground_0").g,
        Ui.solid("foreground_0").b, navHover.hovered ? 0.10 : 0))
    opacity: navTile.controller?.offline === true && navTile.item.offline !== true ? 0.55 : 1
    border.width: 1
    border.color: Ui.tint("foreground_0", navHover.hovered ? 0.30 : 0.12)
    clip: true

    Behavior on color {
      enabled: MotionPolicy.enabled
      ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
    Behavior on border.color {
      enabled: MotionPolicy.enabled
      ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

    Row {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      anchors.leftMargin: Ui.m
      anchors.rightMargin: Ui.m
      spacing: Ui.s

      Text {
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width - 28
        text: String(navTile.item.title ?? "")
        color: navTile.tileLit ? Ui.solid("background_0")
          : Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        elide: Text.ElideRight
        maximumLineCount: 1
      }
      Icon {
        anchors.verticalCenter: parent.verticalCenter
        name: "chevron-right"
        size: 18
        colorKey: navTile.tileLit ? "background_0" : "foreground_1"
      }
    }

    HoverHandler {
      id: navHover
      enabled: !VbContext.contextMenu.hoverBlocked
      cursorShape: Qt.ArrowCursor
    }
    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      cursorShape: Qt.ArrowCursor
      onClicked: mouse => {
        if (navTile.controller === null) return
        if (mouse.button === Qt.RightButton)
          navTile.controller.itemMenuRequested(navTile.item, [], navTile, mouse.x, mouse.y)
        else
          navTile.controller.openItem(navTile.item)
      }
    }
  }
}
