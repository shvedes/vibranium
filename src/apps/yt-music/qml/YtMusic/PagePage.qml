pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Music 1.0

// Generic browse page (explore destinations: charts, new releases,
// moods + categories, see-all lists): back affordance, title header,
// then sections in backend order — heading + See-all when titled,
// track rows with section siblings, cards/tiles for every other
// kind — and a continuation-scoped Load more. DetailPage keeps the
// artist/album/playlist collection header; this page is the plain
// section list those share, without inventing a second header type.
Item {
  id: root

  property YtMusicController controller: null

  readonly property var pageTrack: {
    const item = root.controller?.genericPageItem
    const track = root.controller?.genericPage?.info?.track
    return item?.kind === "track" && track?.id === item.id ? track : null
  }
  readonly property var skeletonItem: pageSkeleton
  readonly property bool skeletonShown: pageSkeleton.visible
  readonly property var flickItem: flick
  // The load-more affordance follows the last section's shape: a
  // card in its flow for card sections, the footer button for
  // track lists.
  readonly property bool lastSectionHasCards: {
    const sections = root.controller !== null
      ? root.controller.genericPageSections : []
    if (sections.length === 0) return false
    const items = sections[sections.length - 1].items ?? []
    for (let i = 0; i < items.length; i++) {
      if (String(items[i].kind ?? "track") !== "track") return true
    }
    return false
  }

  // Nested generic pages reuse this instance (page value never
  // changes, so the Loader does not swap): a new page identity
  // must restart at the top, not inherit the previous page's
  // scroll position mid-tile.
  property Connections pageWatch: Connections {
    target: root.controller

    function onGenericPageItemChanged() {
      flick.contentY = 0
    }
  }

  Flickable {
    id: flick

    anchors.fill: parent
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: pageColumn.implicitHeight + 32

    Column {
      id: pageColumn

      x: 24
      y: 16
      width: parent.width - 48
      spacing: 20

      Item {
        id: pageTitleSlot

        width: parent.width
        height: stickyTitle.sourceHeight
      }

      Column {
        id: pageSkeleton

        width: parent.width
        spacing: Ui.m
        visible: root.controller !== null && root.controller.genericPageLoading
          && root.controller.genericPageSections.length === 0

        SkeletonBar {
          width: 180
          height: 16
          pulse: true
          pulseIndex: 0
        }
        Repeater {
          model: 6

          delegate: TrackRowSkeleton {
            required property int index

            rowIndex: index
          }
        }
      }

      Row {
        width: parent.width
        spacing: Ui.m
        visible: root.pageTrack !== null

        TrackRow {
          objectName: "linkedTrackRow"
          width: parent.width - playTrack.width - parent.spacing
          height: isEpisode ? 84 : 52
          controller: root.controller
          modelData: root.pageTrack
          siblings: root.pageTrack !== null ? [root.pageTrack] : []
        }

        Button {
          id: playTrack
          objectName: "linkedTrackPlay"
          readonly property string trackId: String(root.pageTrack?.id ?? "")
          readonly property bool alreadyUsed: root.controller !== null
            && root.controller.playActionUsed("track", trackId)

          anchors.verticalCenter: parent.verticalCenter
          width: implicitWidth
          label: alreadyUsed ? "Playing" : "Play"
          icon: "play"
          variant: "primary"
          accentColor: Ui.solid(alreadyUsed ? "foreground_1" : "accent")
          enabled: root.pageTrack !== null && root.pageTrack.playable !== false
          actionable: root.controller !== null && root.controller.canPlay && enabled
            && !root.controller.collectionLoading && !alreadyUsed
          onClicked: if (root.controller !== null && root.pageTrack !== null)
            root.controller.playTracks([root.pageTrack], 0, { kind: "track", id: trackId })
        }
      }

      Repeater {
        model: root.controller !== null ? root.controller.genericPageSections : []
        opacity: root.controller !== null && root.controller.genericPageLoading
          && root.controller.genericPageSections.length === 0 ? 0 : 1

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
            // title; card shelves end in the Show-all tile instead.
            more: sectionCol.sectionCards.length === 0
              ? sectionCol.sectionMore : null
            onSeeAll: function(more, title) { root._openMore(more, title) }
          }

          Flow {
            id: cardFlow

            visible: sectionCol.sectionCards.length > 0
            width: parent.width
            spacing: 14
            // Cheap slot geometry for every card; the heavy
            // MediaCard (artwork included) loads only near the
            // viewport, like BrowseTrackList's track rows. The
            // Flow's layout (wrapping, height, LoadMoreCard
            // placement) is unchanged.
            readonly property real topInContent: {
              const content = flick.contentItem
              let offset = 0
              for (let item = cardFlow; item !== null && item !== content; item = item.parent)
                offset += item.y
              return offset
            }
            readonly property real viewportTop: flick.contentY - cardFlow.topInContent
            property bool positioned: false
            onPositioningComplete: positioned = true

            Repeater {
              model: sectionCol.sectionCards
              onModelChanged: cardFlow.positioned = false

              delegate: Item {
                id: cardSlot

                required property var modelData
                required property int index

                readonly property bool hiddenItem: root.controller !== null
                  && root.controller.isItemHidden(cardSlot.modelData)
                // A hidden card leaves the flow once its fade has
                // landed or without ever loading when it was hidden
                // before it scrolled in.
                property bool _cardFadeDone: false
                onHiddenItemChanged: if (!cardSlot.hiddenItem)
                  cardSlot._cardFadeDone = false
                readonly property bool slotHiddenDone: cardSlot.hiddenItem
                  && (cardLoader.item === null || cardSlot._cardFadeDone)

                function _noteCardFade() {
                  // qmllint disable missing-property
                  if (cardSlot.hiddenItem && cardLoader.item !== null
                      && cardLoader.item.opacity <= 0.01)
                    cardSlot._cardFadeDone = true
                  // qmllint enable missing-property
                }

                Connections {
                  target: cardLoader.item
                  ignoreUnknownSignals: true
                  function onOpacityChanged() { cardSlot._noteCardFade() }
                }

                width: root.controller !== null ? root.controller.cardWidthForWidth(cardFlow.width) : 168
                height: cardSlot.slotHiddenDone ? 0 : cardSlot.width
                visible: !cardSlot.slotHiddenDone

                Loader {
                  id: cardLoader

                  anchors.fill: parent
                  onLoaded: cardSlot._noteCardFade()
                  active: cardFlow.positioned && !cardSlot.slotHiddenDone
                    && cardSlot.y + cardSlot.height >= cardFlow.viewportTop - 240
                    && cardSlot.y <= cardFlow.viewportTop + flick.height + 240

                  sourceComponent: MediaCard {
                    modelData: cardSlot.modelData
                    controller: root.controller
                    cardWidth: cardSlot.width
                    siblings: sectionCol.sectionCards
                  }
                }
              }
            }

            BrowseMoreCard {
              controller: root.controller
              target: sectionCol.sectionCards.length > 0 ? sectionCol.sectionMore : null
              sectionTitle: heading.title
              shelfHidden: sectionCol.allHidden
            }

            LoadMoreCard {
              cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
              visible: root.controller !== null
                && sectionCol.index === root.controller.genericPageSections.length - 1
                && !root.controller.genericPageLoading
                && !root.controller.genericAppending
                && root.controller.genericPageContinuation !== ""
              onClicked: if (root.controller !== null) root.controller.loadMoreGenericPage()
            }
          }

          BrowseTrackList {
            viewport: flick
            width: parent.width
            controller: root.controller
            tracks: sectionCol.sectionTracks
            metadata: root.controller?.genericPageFromExplore
              ? root.controller.trackListMetadata : null
          }
        }
      }

      Button {
        focusRing: false
        width: implicitWidth
        label: "Load more"
        visible: root.controller !== null && !root.controller.genericPageLoading
          && !root.controller.genericAppending
          && root.controller.genericPageContinuation !== ""
          && !root.lastSectionHasCards
        onClicked: if (root.controller !== null) root.controller.loadMoreGenericPage()
      }

      EmptyState {
        anchors.horizontalCenter: parent.horizontalCenter
        visible: root.controller !== null && !root.controller.genericPageLoading
          && root.controller.genericPage !== null && root.pageTrack === null
          && root.controller.genericPageSections.length === 0
        iconName: "globe"
        text: "Nothing here yet"
      }
    }
  }

  WheelBoost {
    speed: 0.7
    scrollTarget: flick
  }

  StickyPageTitle {
    id: stickyTitle

    anchors.fill: flick
    z: 5
    flickable: flick
    sourceSlot: pageTitleSlot
    sourceX: pageColumn.x + pageTitleSlot.x
    sourceY: pageColumn.y + pageTitleSlot.y
    title: root.controller !== null ? root.controller.genericPageTitle : ""
    titleSize: 40
  }

  ScrollBar {
    id: pageScrollBar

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

  // Page-local TrackRow-shaped skeleton (inline: the module's
  // public type list is contract-fixed; only the new page types
  // join it). Fixed deterministic widths, pulsed bars.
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
}
