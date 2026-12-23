pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0

// Home: the backend's browse sections as titled card flows.
Item {
  id: root

  property YtMusicController controller: null

  Component.onCompleted: {
    if (root.controller !== null && !root.controller.homeLoaded
        && !root.controller.homeLoading)
      root.controller.loadHome()
  }

  readonly property var skeletonItem: {
    const header = flick.headerItem as FeedHeader
    return header?.skeletonItem ?? null
  }
  readonly property bool skeletonShown: root.skeletonItem?.visible ?? false

  function scrollToTop() { flick.positionViewAtBeginning() }
  readonly property var flickItem: flick

  // Mood-chip switches fade like tab switches (the window's
  // tabFade): a load starting over loaded sections fades them
  // out; at zero the old sections clear for the skeleton (only
  // if that load is still in flight — a fast reply already
  // replaced them and must not be wiped); the reply landing
  // fades the new contents in.
  property real _sectionsFade: 1

  NumberAnimation {
    id: homeFadeOut

    target: root
    property: "_sectionsFade"
    to: 0
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
    onFinished: {
      if (root.controller !== null && root.controller.homeLoading) {
        root.controller._clearHomeSectionsForSwitch()
        // Fade the skeleton in from the same zero the sections
        // faded out to; the reply's landing keeps this one fade
        // running into the new sections.
        homeFadeIn.restart()
      }
    }
  }
  NumberAnimation {
    id: homeFadeIn

    target: root
    property: "_sectionsFade"
    to: 1
    duration: MotionPolicy.duration(Ui.fastMs)
    easing.type: Easing.OutCubic
  }
  property Connections homeLoadWatch: Connections {
    target: root.controller

    function onHomeContinuationChanged() {
      Qt.callLater(root._maybeLoadMoreHome)
    }

    function onHomeLoadingChanged() {
      const c = root.controller
      if (c === null) return
      if (c.homeLoading) {
        if (c.homeSections.length > 0) {
          homeFadeIn.stop()
          homeFadeOut.restart()
        }
      } else {
        homeFadeOut.stop()
        homeFadeIn.restart()
      }
    }
  }

  // Pagination: near the end (within ~1.5 viewport heights), or
  // whenever the loaded content is shorter than the viewport,
  // fetch the next page. One append in flight at a time (the
  // controller guards); a failed page waits for the footer's
  // retry instead of looping here.
  function _maybeLoadMoreHome() {
    const c = root.controller
    if (c === null || !c.homeLoaded || c.homeLoading || c.homeAppending
        || c.homePageFailed || c.homeContinuation === ""
        || !(flick.height > 0)) return
    const remaining = flick.originY + flick.contentHeight - flick.height - flick.contentY
    if (flick.contentHeight <= flick.height
        || remaining <= 1.5 * flick.height)
      c.loadMoreHome()
  }
  readonly property bool homePillSelected: root.controller !== null
    && !(root.controller.homeInfo.chips ?? []).some(function(c) {
      return c.selected === true
    })
  // Mood pills scale with the window: type and padding grow
  // together (natural size at <=1152px page width, up to 1.75x
  // on very wide windows).
  readonly property real chipWidthScale:
    Math.max(1, Math.min(1.75, root.width / 1152))

  ListView {
    id: flick

    anchors.fill: parent
    anchors.leftMargin: 24
    anchors.rightMargin: 24
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    currentIndex: -1
    // Keep nearby shelves ready while releasing distant cards and their artwork.
    cacheBuffer: 380
    model: root.controller?.homeSectionModel ?? null
    onContentYChanged: Qt.callLater(root._maybeLoadMoreHome)
    onContentHeightChanged: Qt.callLater(root._maybeLoadMoreHome)
    onHeightChanged: Qt.callLater(root._maybeLoadMoreHome)

    header: FeedHeader {
      skeletonItem: homeSkeleton

      width: flick.width
      topPadding: 16
      bottomPadding: moodChips.visible && flick.count > 0 ? 20 : 0
      spacing: 20

      // Mood chips (info.chips): tapping re-browses home with the
      // chip's params; the selected chip leaves via deselectParams.
      Flickable {
        id: moodChips

        visible: root.controller !== null
          && Array.isArray(root.controller.homeInfo.chips)
          && root.controller.homeInfo.chips.length > 0
        width: parent.width
        height: chipRow.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.HorizontalFlick
        contentWidth: chipRow.implicitWidth
        contentHeight: height

        Row {
          id: chipRow

          height: parent.height
          spacing: Ui.s

          // Permanent Home pill: always first, resets to the plain
          // home feed; lit while no mood chip is selected.
          HomeMoodChip {
            chipData: ({ title: "Home", params: "", selected: root.homePillSelected })
            onActivated: if (root.controller !== null)
              root.controller.tapHomeChip({
                selected: root.homePillSelected, params: "",
                deselectParams: "" })
          }

          Repeater {
            model: root.controller !== null
              && Array.isArray(root.controller.homeInfo.chips)
              ? root.controller.homeInfo.chips : []

            delegate: HomeMoodChip {
              required property var modelData
              required property int index

              chipData: modelData
              onActivated: root.controller.tapHomeChip(modelData)
            }
          }
        }
      }

      // Content-shaped skeleton: two shelves, each a heading bar
      // over a MediaCard flow, mirroring the loaded home layout.
      Column {
        id: homeSkeleton

        width: parent.width
        spacing: 20
        opacity: root._sectionsFade
        visible: root.controller !== null && root.controller.homeLoading
          && root.controller.homeSections.length === 0

        Repeater {
          model: 2

          delegate: Column {
            id: shelfCol

            required property int index

            width: parent ? parent.width : 0
            spacing: Ui.m

            SkeletonBar {
              width: 150
              height: 16
              pulse: true
              pulseIndex: shelfCol.index * 6
            }
            Flow {
              width: parent.width
              spacing: 14

              Repeater {
                model: 6

                delegate: MediaCardSkeleton {
                  required property int index

                  cardIndex: shelfCol.index * 6 + index
                  cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
                }
              }
            }
          }
        }
      }

      EmptyState {
        anchors.horizontalCenter: parent.horizontalCenter
        opacity: root._sectionsFade
        visible: root.controller !== null && root.controller.homeLoaded
          && !root.controller.homeLoading && root.controller.homeSections.length === 0
        iconName: "music"
        text: "Nothing here yet"
      }
    }

    delegate: Column {
      id: sectionCol

      objectName: "homeSection"
      opacity: root._sectionsFade

      required property var section
      required property int index

      width: flick.width
      height: visible ? implicitHeight : 0
      bottomPadding: index + 1 < flick.count ? 20 : 0
      spacing: Ui.m

      readonly property var sectionItems: section.items ?? []
      readonly property bool allHidden: root.controller !== null
        && root.controller.allItemsHidden(sectionCol.sectionItems)
      // The section leaves the layout once its collapsing
      // children have landed (heading height only remains).
      property bool _collapseDone: false
      onAllHiddenChanged: if (!sectionCol.allHidden)
        sectionCol._collapseDone = false
      onImplicitHeightChanged: if (sectionCol.allHidden
          && sectionCol.implicitHeight <= 120)
        sectionCol._collapseDone = true

      visible: !sectionCol.allHidden || !sectionCol._collapseDone

      SectionHeading {
        title: String(sectionCol.section.title ?? "")
        more: sectionCol.section.more ?? null
        onSeeAll: function(more, title) {
          if (root.controller !== null)
            root.controller.openItem({
              kind: String(more.kind ?? "page"),
              id: String(more.id ?? ""),
              params: String(more.params ?? ""),
              title: title })
        }
      }

      Flow {
        id: tiles

        width: parent.width
        spacing: 14
        // Cheap slot geometry for every card in the shelf; the
        // heavy MediaCard (artwork included) loads only near the
        // viewport, like BrowseTrackList's track rows. The
        // ListView already releases distant shelves whole; this
        // releases the below-the-fold rows of the visible shelf.
        readonly property real topInContent: {
          const content = flick.contentItem
          let offset = 0
          for (let item = tiles; item !== null && item !== content; item = item.parent)
            offset += item.y
          return offset
        }
        readonly property real viewportTop: flick.contentY - tiles.topInContent
        property bool positioned: false
        onPositioningComplete: positioned = true

        Repeater {
          model: sectionCol.sectionItems
          onModelChanged: tiles.positioned = false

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

            width: root.controller !== null ? root.controller.cardWidthForWidth(tiles.width) : 168
            height: cardSlot.slotHiddenDone ? 0 : cardSlot.width
            visible: !cardSlot.slotHiddenDone

            Loader {
              id: cardLoader

              anchors.fill: parent
              onLoaded: cardSlot._noteCardFade()
              active: tiles.positioned && !cardSlot.slotHiddenDone
                && cardSlot.y + cardSlot.height >= tiles.viewportTop - 240
                && cardSlot.y <= tiles.viewportTop + flick.height + 240

              sourceComponent: MediaCard {
                modelData: cardSlot.modelData
                controller: root.controller
                cardWidth: cardSlot.width
                siblings: sectionCol.sectionItems
              }
            }
          }
        }
      }
    }

    // Append footer: spinner while the next page loads, inline
    // retry when it failed (append failures never surface as a
    // page-level error).
    footer: Item {
      id: appendFooter

      objectName: "homeAppendFooter"

      width: flick.width
      height: _showControls ? 68 : 16
      readonly property bool _showControls: root.controller !== null
        && root.controller.homeSections.length > 0
        && (root.controller.homeAppending || root.controller.homePageFailed)

      IconButton {
        anchors.centerIn: parent
        anchors.verticalCenterOffset: -8
        visible: appendFooter._showControls && root.controller.homeAppending
        name: "update"
        iconSpinning: true
        flat: true
        takesFocus: false
        enabled: false
      }
      Button {
        objectName: "homeRetryButton"

        anchors.centerIn: parent
        anchors.verticalCenterOffset: -8
        width: implicitWidth
        variant: "ghost"
        icon: "update"
        label: "Retry"
        visible: appendFooter._showControls && root.controller.homePageFailed
          && !root.controller.homeAppending
        onClicked: if (root.controller !== null)
          root.controller.loadMoreHome()
      }
    }
  }

  component FeedHeader: Column {
    property Item skeletonItem
  }

  WheelBoost {
    speed: 0.7
    scrollTarget: flick
  }

  ScrollBar {
    flickable: flick
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
  }

  // Home mood chip: the search target chip's look (accent fill +
  // dark ink when selected, ghost otherwise), label from the chip.
  component HomeMoodChip: Rectangle {
    id: chipRoot

    property var chipData: ({})
    signal activated()

    objectName: "homeMoodChip"
    readonly property bool selected: chipRoot.chipData.selected === true
    readonly property var labelItem: chipLabel

    // Equal internal padding on both axes, scaled with the label
    // type (see chipWidthScale): the pill grows proportionally
    // with the window instead of only gaining padding. Vertical
    // padding is trimmed by the line box's excess leading above
    // the glyph caps, so the *visual* padding around the glyphs
    // is even on both axes (the raw label height includes that
    // leading, which would otherwise read as extra top/bottom
    // space).
    readonly property real _padH: Ui.s * root.chipWidthScale
    // Cap height is not exposed on QML FontMetrics; xHeight * 1.4
    // approximates it for the pill's mixed-case labels.
    readonly property real _padV: Math.max(2,
      chipRoot._padH - Math.max(0,
        (chipMetrics.lineSpacing - chipMetrics.xHeight * 1.4) / 2))
    implicitWidth: chipLabel.implicitWidth + 2 * chipRoot._padH
    implicitHeight: chipLabel.implicitHeight + 2 * chipRoot._padV
    radius: RoundingPolicy.radius
    color: chipRoot.selected ? Ui.solid("accent") : "transparent"
    border.width: 1
    border.color: chipRoot.selected ? Ui.solid("accent")
      : Ui.tint("foreground_1",
        chipArea.containsMouse && !VbContext.contextMenu.hoverBlocked
          ? 0.5 : 0.3)

    Behavior on color { ColorAnim {} }
    Behavior on border.color { ColorAnim {} }

    Text {
      id: chipLabel

      anchors.centerIn: parent
      text: String(chipRoot.chipData.title ?? "")
      color: chipRoot.selected ? Ui.solid("background_0")
        : Ui.tint("foreground_1", 0.75)
      font.family: Ui.fontFamily
      font.pixelSize: Math.round(Ui.fontS * root.chipWidthScale)
      font.weight: Font.Black
      textFormat: Text.PlainText
    }

    FontMetrics {
      id: chipMetrics

      font: chipLabel.font
    }

    MouseArea {
      id: chipArea

      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.ArrowCursor
      onClicked: chipRoot.activated()
    }
  }

  // MediaCard-shaped shelf skeleton (inline: the module's public
  // type list is contract-fixed, so page-local skeletons stay
  // file-local). Fixed deterministic title widths, pulsed bars.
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
