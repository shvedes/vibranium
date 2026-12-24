pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0
import "BrowseSections.js" as BrowseSections

// Search: one field (300ms debounce, a real delay) over a
// paginated, generation-fenced browse reply. Track results are
// TrackRows; album/artist/playlist results are plain rows that
// open their detail page.
Item {
  id: root

  property YtMusicController controller: null

  readonly property var skeletonItem: searchSkeleton
  readonly property bool skeletonShown: searchSkeleton.visible
  // Filtered collection types render as card flows; songs/videos
  // (and the unfiltered shelves) keep the row list.
  readonly property bool cardMode: root.controller !== null
    && ["artists", "albums", "playlists", "podcasts"]
      .indexOf(root.controller.searchType) >= 0
  // Unfiltered search renders the backend sections as-is: titled
  // shelves with tracks as rows and collections as cards.
  readonly property bool allMode: root.controller !== null
    && root.controller.searchType === "all"
  readonly property bool showRecents: root.controller !== null
    && root.controller.searchQuery.trim() === ""
    && !root.controller.searchDone && !root.controller.searchLoading
    && root.controller.recentSearches.length > 0
  // Opening the Search tab lands the caret in the field; the
  // window routes content taps here so a click anywhere else
  // releases it again (page-local geometry, field-local owner).
  function focusSearch() {
    searchField.grabFocus()
  }

  function releaseSearchFocusOutside(pointInPage) {
    if (pointInPage === null || pointInPage === undefined) return false
    const inside = pointInPage.x >= searchField.x
      && pointInPage.y >= searchField.y
      && pointInPage.x <= searchField.x + searchField.width
      && pointInPage.y <= searchField.y + searchField.height
    if (inside) return false
    searchField.releaseFocus()
    return true
  }

  // Deferred to the next turn: at completion the freshly swapped
  // page may not be the scene's active item yet, and an early
  // grab is dropped instead of held.
  Component.onCompleted: Qt.callLater(root.focusSearch)

  readonly property bool allLastSectionHasCards: {
    if (root.controller === null) return false
    const sections = root.controller.searchSections
    if (sections.length === 0) return false
    const items = sections[sections.length - 1].items ?? []
    for (let i = 0; i < items.length; i++) {
      if (String(items[i].kind ?? "track") !== "track") return true
    }
    return false
  }

  InputField {
    id: searchField

    anchors.left: parent.left
    anchors.top: parent.top
    anchors.margins: 24
    // Same width as the type-chip strip below (capped by the
    // page when the strip itself scrolls sideways).
    width: chipRow.implicitWidth > 0
      ? Math.min(chipRow.implicitWidth, parent.width - 48)
      : Math.min(560, parent.width - 48)
    height: 44
    placeholder: "Search or paste a YouTube Music link"
    inputRole: "search"
    value: root.controller !== null ? root.controller.searchQuery : ""
    onEdited: function(text) {
      if (root.controller !== null) root.controller.editSearchQuery(text)
      searchDebounce.restart()
      suggestDebounce.restart()
    }
    onAccepted: function() {
      searchDebounce.stop()
      suggestDebounce.stop()
      if (root.controller !== null) root.controller.submitSearch()
    }
  }

  // Debounce is a legitimate timer: a real delay between typing
  // and the request, never an animation sync.
  Timer {
    id: searchDebounce

    interval: 300
    repeat: false
    onTriggered: if (root.controller !== null) root.controller.runSearch()
  }

  // Suggestions ask sooner than the search itself (they are the
  // point of typing); same legitimate-delay pattern.
  Timer {
    id: suggestDebounce

    interval: 150
    repeat: false
    onTriggered: if (root.controller !== null)
      root.controller.requestSuggest(root.controller.searchQuery)
  }

  // The suggest dropdown rides over the results while the field is
  // focused and the reply matches the current text; submitting (or
  // landing results for this exact query) dismisses it.
  // Probe handle: the page wheel handler (not reachable by tree
  // traversal — handlers are not visual children).
  readonly property var wheelBoostItem: pageWheelBoost

  // Probe handle: the chip strip the field's width mirrors.
  readonly property var chipRowItem: chipRow

  readonly property bool suggestVisible: root.controller !== null
    && searchField.activeFocus
    && root.controller.searchQuery.trim() !== ""
    && root.controller._suggestForQuery === root.controller.searchQuery.trim()
    && !(root.controller.searchDone
         && root.controller._activeSearch === root.controller.searchQuery.trim())
    && (root.controller.suggestQueries.length
        + root.controller.suggestHistory.length > 0)

  // Target chips: one per backend searchType, in rail order.
  // Horizontally scrollable where the window is narrow.
  Flickable {
    id: searchTypeRow

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: searchField.bottom
    anchors.leftMargin: 24
    anchors.rightMargin: 24
    anchors.topMargin: Ui.m
    height: 36
    clip: true
    boundsBehavior: Flickable.StopAtBounds
    flickableDirection: Flickable.HorizontalFlick
    contentWidth: chipRow.implicitWidth
    contentHeight: height

    Row {
      id: chipRow

      height: parent.height
      spacing: Ui.s

      Repeater {
        model: root.controller !== null ? root.controller.searchTypeList : []

        delegate: SearchTargetChip {
          required property var modelData
          required property int index

          readonly property var _icons: ({ all: "grid", songs: "music-track",
            videos: "play", artists: "music-artist", albums: "music-album",
            playlists: "list", podcasts: "mic-on", episodes: "clock" })

          text: String(modelData.label ?? "")
          iconName: String(_icons[String(modelData.t ?? "")] ?? "search")
          selected: root.controller !== null
            && root.controller.searchType === String(modelData.t ?? "")
          onClicked: if (root.controller !== null)
            root.controller.setSearchType(String(modelData.t ?? "songs"))
        }
      }
    }
  }

  Item {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.top: searchTypeRow.bottom
    anchors.leftMargin: 24
    anchors.rightMargin: 24
    anchors.topMargin: Ui.m
    anchors.bottomMargin: 24

    WheelBoost {
      id: pageWheelBoost

      speed: 0.7
      scrollTarget: root.allMode ? allFlick
        : root.cardMode ? cardFlick
        : root.showRecents ? recentFlick : searchList
    }

    ListView {
      id: searchList

      // Skeleton->results fade (chips/ListViews all-flick below).
      opacity: root.controller !== null && root.controller.searchLoading
        && root.controller.searchItems.length === 0 ? 0 : 1

      anchors.fill: parent
      anchors.rightMargin: searchScrollBar.insetNeeded
      clip: true
      interactive: false
      boundsBehavior: Flickable.StopAtBounds
      cacheBuffer: 600
      visible: !root.cardMode && !root.allMode && !root.showRecents
      model: root.controller !== null ? root.controller.searchItems : []
      footer: Item {
        width: parent ? parent.width : 0
        height: searchMoreButton.visible ? 48 : 0

        Button {
          focusRing: false
          id: searchMoreButton

          anchors.centerIn: parent
          width: implicitWidth
          label: "Load more"
          visible: root.controller !== null && root.controller.searchDone
            && !root.controller.searchAppending
            && root.controller.searchContinuation !== ""
          onClicked: if (root.controller !== null) root.controller.loadMoreSearch()
        }
      }

      delegate: Item {
        id: resultRow

        required property var modelData
        required property int index

        property string _artUrl: ""

        function _ensureArt() {
          if (root.controller === null) return
          const u = String(modelData.artworkUrl ?? "")
          if (u === _artUrl) return
          if (_artUrl !== "")
            root.controller.releaseArtworkDemand(_artUrl, 80)
          _artUrl = u
          if (u !== "") root.controller.ensureArtwork(u, 80)
        }

        readonly property bool hiddenItem: root.controller !== null
          && root.controller.isItemHidden(resultRow.modelData)

        width: parent ? parent.width : 0
        height: resultRow.hiddenItem ? 0
          : (root._isTrackKind(modelData)
              ? (String(modelData.itemType ?? "") === "episode"
                  || String(modelData.videoType ?? "") === "episode"
                  ? 84 : 52)
              : 56)
        visible: !resultRow.hiddenItem
        clip: true
        opacity: resultRow.hiddenItem ? 0 : 1

        Component.onCompleted: _ensureArt()
        onModelDataChanged: _ensureArt()
        Component.onDestruction: {
          if (_artUrl !== "" && root.controller !== null)
            root.controller.releaseArtworkDemand(_artUrl, 80)
        }

        TrackRow {
          id: searchTrackRow

          anchors.fill: parent
          visible: root._isTrackKind(resultRow.modelData)
          controller: root.controller
          siblings: root.controller !== null
            ? root.controller.visibleItems(root.controller.searchItems) : []
          modelData: resultRow.modelData
          index: resultRow.index
        }

        Item {
          anchors.fill: parent
          visible: !root._isTrackKind(resultRow.modelData)

          Rectangle {
            anchors.fill: parent
            color: resultRowArea.containsMouse
              && !VbContext.contextMenu.hoverBlocked
              ? Ui.tint("foreground_1", 0.07) : "transparent"
          }

          Row {
            anchors.fill: parent
            anchors.leftMargin: Ui.m
            anchors.rightMargin: Ui.m
            spacing: Ui.m

            Rectangle {
              anchors.verticalCenter: parent.verticalCenter
              width: 40
              height: 40
              radius: RoundingPolicy.radius
              color: Ui.solid("background_2")
              clip: true

              Image {
                id: rowArt

                anchors.fill: parent
                asynchronous: true
                cache: true
                fillMode: Image.PreserveAspectCrop
                onStatusChanged: if (status === Image.Error
                    && root.controller !== null)
                  root.controller.invalidateArtwork(
                    String(resultRow.modelData.artworkUrl ?? ""), 80)
                source: root.controller !== null
                  ? root.controller.artworkSourceForUrl(
                      String(resultRow.modelData.artworkUrl ?? ""), 80) : ""
              }
              Icon {
                anchors.centerIn: parent
                visible: rowArt.status !== Image.Ready
                name: String(resultRow.modelData.kind ?? "") === "artist" ? "music-artist"
                  : String(resultRow.modelData.kind ?? "") === "album" ? "music-album" : "list"
                size: 16
                colorKey: "foreground_1"
                opacity: 0.5
              }
            }

            Column {
              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - 110
              spacing: 1

              Text {
                width: parent.width
                text: String(resultRow.modelData.title ?? "")
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                font.bold: true
                elide: Text.ElideRight
                maximumLineCount: 1
              }
              Text {
                width: parent.width
                text: root._resultSubtitle(resultRow.modelData)
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                elide: Text.ElideRight
                maximumLineCount: 1
              }
            }

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "chevron-right"
              size: 14
              colorKey: "foreground_1"
              opacity: 0.5
            }
          }

          MouseArea {
            id: resultRowArea

            anchors.fill: parent
            hoverEnabled: true
            cursorShape: Qt.ArrowCursor
            onClicked: if (root.controller !== null)
              root.controller.openItem(resultRow.modelData)
          }
        }
      }
    }

    // Filtered collections (artists/albums/playlists): the same
    // items as a MediaCard flow, like the typed shelves. The list
    // above owns every other mode unchanged.
    Flickable {
      id: cardFlick

      opacity: root.controller !== null && root.controller.searchLoading
        && root.controller.searchItems.length === 0 ? 0 : 1

      anchors.fill: parent
      anchors.rightMargin: cardScrollBar.insetNeeded
      clip: true
      interactive: false
      boundsBehavior: Flickable.StopAtBounds
      visible: root.cardMode && !root.showRecents
      contentHeight: cardColumn.implicitHeight + 8

      Column {
        id: cardColumn

        width: parent.width
        spacing: Ui.m

        Flow {
          id: searchCardFlow

          width: parent.width
          spacing: 14
          // Cheap slot geometry for every card; the heavy
          // MediaCard (artwork included) loads only near the
          // viewport, like BrowseTrackList's track rows. Search
          // appends through Load more, so an eager flow grows
          // without bound.
          readonly property real topInContent: {
            const content = cardFlick.contentItem
            let offset = 0
            for (let item = searchCardFlow; item !== null && item !== content; item = item.parent)
              offset += item.y
            return offset
          }
          readonly property real viewportTop: cardFlick.contentY - searchCardFlow.topInContent
          property bool positioned: false
          onPositioningComplete: positioned = true

          Repeater {
            model: root.controller !== null ? root.controller.searchItems : []
            onModelChanged: searchCardFlow.positioned = false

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

              width: root.controller !== null ? root.controller.cardWidthForWidth(searchCardFlow.width) : 168
              height: cardSlot.slotHiddenDone ? 0 : cardSlot.width
              visible: !cardSlot.slotHiddenDone

              Loader {
                id: cardLoader

                anchors.fill: parent
                onLoaded: cardSlot._noteCardFade()
                active: searchCardFlow.positioned && !cardSlot.slotHiddenDone
                  && cardSlot.y + cardSlot.height >= searchCardFlow.viewportTop - 240
                  && cardSlot.y <= searchCardFlow.viewportTop + cardFlick.height + 240

                sourceComponent: MediaCard {
                  modelData: cardSlot.modelData
                  controller: root.controller
                  cardWidth: cardSlot.width
                  siblings: root.controller !== null ? root.controller.searchItems : []
                }
              }
            }
          }

          // Card views load more as one more card in the grid;
          // list views keep the regular footer button above.
          LoadMoreCard {
            cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
            visible: root.controller !== null && root.controller.searchDone
              && !root.controller.searchAppending
              && root.controller.searchContinuation !== ""
            onClicked: if (root.controller !== null) root.controller.loadMoreSearch()
          }
        }
      }
    }

    ScrollBar {
      id: searchScrollBar

      flickable: searchList
      anchors.right: parent.right
      anchors.rightMargin: 1
      anchors.top: parent.top
      anchors.topMargin: 8
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 8
      thickness: 3
      visible: !root.cardMode && !root.allMode && !root.showRecents
    }

    ScrollBar {
      id: cardScrollBar

      flickable: root.showRecents ? recentFlick
        : root.allMode ? allFlick : cardFlick
      anchors.right: parent.right
      anchors.rightMargin: 1
      anchors.top: parent.top
      anchors.topMargin: 8
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 8
      thickness: 3
      visible: root.cardMode || root.allMode || root.showRecents
    }

    // All-mode: backend sections as-is — heading + See-all per
    // section, tracks as rows, collections as cards, like the
    // generic page view. Load more follows the last section's
    // shape (card in its flow, or the footer button for tracks).
    Flickable {
      id: allFlick
      objectName: "searchAllFlick"

      opacity: root.controller !== null && root.controller.searchLoading
        && root.controller.searchItems.length === 0 ? 0 : 1

      anchors.fill: parent
      anchors.rightMargin: cardScrollBar.insetNeeded
      clip: true
      interactive: false
      boundsBehavior: Flickable.StopAtBounds
      visible: root.allMode && !root.showRecents
      contentHeight: allColumn.implicitHeight + 8

      Column {
        id: allColumn

        width: parent.width
        spacing: Ui.m

        Repeater {
          model: root.controller !== null ? root.controller.searchSections : []

          delegate: Column {
            id: sectionCol

            required property var modelData
            required property int index

            width: parent ? parent.width : 0
            spacing: Ui.m

            readonly property var sectionItems: modelData.items ?? []
            // The exact-match top result (first item, marked by
            // the backend): it renders once as the hero above this
            // section and is excluded from the tracks/cards below
            // (the songs after it stay as its top songs).
            readonly property int topIndex: {
              for (let i = 0; i < sectionCol.sectionItems.length; i++) {
                if (sectionCol.sectionItems[i].topResult === true)
                  return i
              }
              return -1
            }
            readonly property var topItem: sectionCol.topIndex >= 0
              ? sectionCol.sectionItems[sectionCol.topIndex] : null
            readonly property var sectionTracks: {
              const out = []
              for (let i = 0; i < sectionCol.sectionItems.length; i++) {
                if (i === sectionCol.topIndex) continue
                if (String(sectionCol.sectionItems[i].kind ?? "track") === "track")
                  out.push(sectionCol.sectionItems[i])
              }
              return out
            }
            readonly property var sectionCards: {
              const out = []
              for (let i = 0; i < sectionCol.sectionItems.length; i++) {
                if (i === sectionCol.topIndex) continue
                if (String(sectionCol.sectionItems[i].kind ?? "track") !== "track")
                  out.push(sectionCol.sectionItems[i])
              }
              return out
            }
            readonly property var topPlaySiblings: sectionCol.topItem !== null
              ? [sectionCol.topItem].concat(sectionCol.sectionTracks) : []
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
            // Mixed track shelves (live All merges songs, videos
            // and podcast episodes into one list) split into
            // per-type groups with their own subheadings, like the
            // card groups below.
            readonly property var trackGroups: {
              const order = ["track", "video", "episode"]
              const labels = { track: "Songs", video: "Videos",
                episode: "Podcasts" }
              const byKind = {}
              for (let i = 0; i < sectionCol.sectionTracks.length; i++) {
                const it = sectionCol.sectionTracks[i]
                const t = String(it.itemType ?? "")
                const k = t === "video" ? "video"
                  : (t === "episode" || t === "podcast") ? "episode" : "track"
                if (byKind[k] === undefined) byKind[k] = []
                byKind[k].push(it)
              }
              const out = []
              for (let i = 0; i < order.length; i++) {
                if (byKind[order[i]] !== undefined)
                  out.push({ kind: order[i], label: labels[order[i]],
                    items: byKind[order[i]] })
              }
              return out
            }
            // Section heading: backend/derived title wins; a lone
            // track group lends its label when the backend shelf is
            // untitled (stale-daemon pages included).
            readonly property string headingText: {
              // A top-result section's heading is the hero itself;
              // only a backend-given title still heads it.
              if (sectionCol.topItem !== null)
                return BrowseSections.backendTitle(sectionCol.modelData)
              const h = BrowseSections.searchHeading(sectionCol.modelData)
              if (h !== "") return h
              return sectionCol.trackGroups.length === 1
                ? String(sectionCol.trackGroups[0].label ?? "") : ""
            }
            // Mixed card sections (live shelves merge artists,
            // albums and playlists into one section) split into
            // per-kind groups with their own headings.
            readonly property var cardGroups: {
              const order = ["artist", "album", "playlist", "page"]
              const labels = { artist: "Artists", album: "Albums",
                playlist: "Playlists", page: "More" }
              const byKind = {}
              const seen = []
              for (let i = 0; i < sectionCol.sectionCards.length; i++) {
                const it = sectionCol.sectionCards[i]
                const k = String(it.kind ?? "track")
                if (byKind[k] === undefined) {
                  byKind[k] = []
                  seen.push(k)
                }
                byKind[k].push(it)
              }
              const out = []
              for (let i = 0; i < order.length; i++) {
                if (byKind[order[i]] !== undefined)
                  out.push({ kind: order[i], label: labels[order[i]],
                    items: byKind[order[i]] })
              }
              for (let i = 0; i < seen.length; i++) {
                if (order.indexOf(seen[i]) < 0)
                  out.push({ kind: seen[i], label: "",
                    items: byKind[seen[i]] })
              }
              return out
            }

            Item {
              width: parent.width
              height: 14
            }
            SectionHeading {
              title: sectionCol.headingText
              // List sections keep the See-all button beside the
              // title; card shelves end in the Show-all tile
              // instead.
              more: sectionCol.cardGroups.length === 0
                ? sectionCol.sectionMore : null
              onSeeAll: function(more, title) {
                if (root.controller !== null)
                  root.controller.openItem({
                    kind: String(more.kind ?? "page"),
                    id: String(more.id ?? ""),
                    params: String(more.params ?? ""),
                    title: title })
              }
            }

            TopResultHero {
              visible: sectionCol.topItem !== null
              width: parent.width
              item: sectionCol.topItem
              playSiblings: sectionCol.topPlaySiblings
            }

            Column {
              visible: sectionCol.sectionCards.length > 0
              width: parent.width
              spacing: Ui.m

              Repeater {
                model: sectionCol.cardGroups

                delegate: Column {
                  id: groupCol

                  required property var modelData
                  required property int index

                  width: parent ? parent.width : 0
                  spacing: Ui.m

                  Text {
                    visible: sectionCol.cardGroups.length > 1
                      && String(groupCol.modelData.label ?? "") !== ""
                    width: parent.width
                    text: String(groupCol.modelData.label ?? "")
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: 24
                    font.bold: true
                    elide: Text.ElideRight
                    maximumLineCount: 1
                  }
                  Flow {
                    id: allCardFlow

                    width: parent.width
                    spacing: 14
                    // Cheap slot geometry for every card; the heavy
                    // MediaCard (artwork included) loads only near
                    // the viewport (see the card-mode flow above).
                    readonly property real topInContent: {
                      const content = allFlick.contentItem
                      let offset = 0
                      for (let item = allCardFlow; item !== null && item !== content; item = item.parent)
                        offset += item.y
                      return offset
                    }
                    readonly property real viewportTop: allFlick.contentY - allCardFlow.topInContent
                    property bool positioned: false
                    onPositioningComplete: positioned = true

                    Repeater {
                      model: groupCol.modelData.items ?? []
                      onModelChanged: allCardFlow.positioned = false

                      delegate: Item {
                        id: allCardSlot

                        required property var modelData
                        required property int index

                        readonly property bool hiddenItem: root.controller !== null
                          && root.controller.isItemHidden(allCardSlot.modelData)
                        // A hidden card leaves the flow once its fade
                        // has landed or without ever loading when it
                        // was hidden before it scrolled in.
                        property bool _cardFadeDone: false
                        onHiddenItemChanged: if (!allCardSlot.hiddenItem)
                          allCardSlot._cardFadeDone = false
                        readonly property bool slotHiddenDone: allCardSlot.hiddenItem
                          && (allCardLoader.item === null || allCardSlot._cardFadeDone)

                        function _noteCardFade() {
                          // qmllint disable missing-property
                          if (allCardSlot.hiddenItem && allCardLoader.item !== null
                              && allCardLoader.item.opacity <= 0.01)
                            allCardSlot._cardFadeDone = true
                          // qmllint enable missing-property
                        }

                        Connections {
                          target: allCardLoader.item
                          ignoreUnknownSignals: true
                          function onOpacityChanged() { allCardSlot._noteCardFade() }
                        }

                        width: root.controller !== null ? root.controller.cardWidthForWidth(allCardFlow.width) : 168
                        height: allCardSlot.slotHiddenDone ? 0 : allCardSlot.width
                        visible: !allCardSlot.slotHiddenDone

                        Loader {
                          id: allCardLoader

                          anchors.fill: parent
                          onLoaded: allCardSlot._noteCardFade()
                          active: allCardFlow.positioned && !allCardSlot.slotHiddenDone
                            && allCardSlot.y + allCardSlot.height >= allCardFlow.viewportTop - 240
                            && allCardSlot.y <= allCardFlow.viewportTop + allFlick.height + 240

                          sourceComponent: MediaCard {
                            modelData: allCardSlot.modelData
                            controller: root.controller
                            cardWidth: allCardSlot.width
                            siblings: groupCol.modelData.items ?? []
                          }
                        }
                      }
                    }

                    BrowseMoreCard {
                      controller: root.controller
                      target: groupCol.index === sectionCol.cardGroups.length - 1
                        ? sectionCol.sectionMore : null
                      sectionTitle: sectionCol.headingText
                      shelfHidden: sectionCol.allHidden
                    }

                    LoadMoreCard {
                      cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
                      visible: root.controller !== null
                        && groupCol.index === sectionCol.cardGroups.length - 1
                        && sectionCol.index === root.controller.searchSections.length - 1
                        && !root.controller.searchAppending
                        && root.controller.searchContinuation !== ""
                      onClicked: if (root.controller !== null) root.controller.loadMoreSearch()
                    }
                  }
                }
              }
            }

            Column {
              visible: sectionCol.sectionTracks.length > 0
              width: parent.width
              spacing: Ui.m

              Repeater {
                model: sectionCol.trackGroups

                delegate: Column {
                  id: trackGroupCol

                  required property var modelData
                  required property int index

                  width: parent ? parent.width : 0
                  spacing: Ui.m

                  Text {
                    visible: sectionCol.trackGroups.length > 1
                    width: parent.width
                    text: String(trackGroupCol.modelData.label ?? "")
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: 24
                    font.bold: true
                    elide: Text.ElideRight
                    maximumLineCount: 1
                  }
                  BrowseTrackList {
                    viewport: allFlick
                    width: parent.width
                    controller: root.controller
                    tracks: trackGroupCol.modelData.items ?? []
                  }
                }
              }
            }
          }
        }

        Button {
          focusRing: false
          width: implicitWidth
          label: "Load more"
          visible: root.controller !== null && root.controller.searchDone
            && !root.controller.searchAppending
            && root.controller.searchContinuation !== ""
            && !root.allLastSectionHasCards
          onClicked: if (root.controller !== null) root.controller.loadMoreSearch()
        }
      }
    }

    // Recent searches: the empty-query landing as a typed page,
    // like All results — one section per search type (controller
    //.recentSections), list rows for songs/videos/all and card
    // tiles for the collection types. Rows/tiles re-run their
    // query in their recorded type, the x removes one entry,
    // Clear empties the history. Content keeps the page margins
    // and the scrollbar inset on every side, hover included.
    Flickable {
      id: recentFlick

      anchors.fill: parent
      anchors.rightMargin: cardScrollBar.insetNeeded
      clip: true
      interactive: false
      boundsBehavior: Flickable.StopAtBounds
      visible: root.showRecents
      contentHeight: recentColumn.implicitHeight + 8

      Column {
        id: recentColumn

        width: parent.width
        spacing: Ui.s

        Item {
          width: parent.width
          height: Math.max(recentTitle.implicitHeight, recentClear.implicitHeight)

          Text {
            id: recentTitle

            anchors.verticalCenter: parent.verticalCenter
            text: "Recent searches"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: 34
            font.bold: true
          }
          Button {
            id: recentClear

            focusRing: false
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            width: implicitWidth
            variant: "ghost"
            label: root.controller !== null
              && root.controller.searchType === "all" ? "Clear all" : "Clear"
            onClicked: if (root.controller !== null)
              root.controller.clearRecentSearches(root.controller.searchType)
          }
        }

        Repeater {
          model: root.controller !== null
            ? root.controller.recentSectionsFor(root.controller.searchType) : []

          delegate: Column {
            id: recentSectionCol

            required property var modelData
            required property int index

            width: parent ? parent.width : 0
            spacing: Ui.s

            readonly property bool tiles: ["artists", "albums", "playlists"]
              .indexOf(String(recentSectionCol.modelData.type ?? "")) >= 0
            readonly property var entries: recentSectionCol.modelData.entries ?? []

            Text {
              width: parent.width
              text: String(recentSectionCol.modelData.label ?? "")
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: 24
              font.bold: true
              elide: Text.ElideRight
              maximumLineCount: 1
            }

            // List rows wrap into columns so a wide page fills
            // its band instead of stretching each row full width
            // with the text short and the x stranded far right.
            Flow {
              id: recentRowFlow

              visible: !recentSectionCol.tiles
              width: parent.width
              spacing: Ui.s

              readonly property int cols: width >= 1000 ? 3
                : width >= 620 ? 2 : 1

              Repeater {
                model: recentSectionCol.entries

                delegate: Item {
                  id: recentRow

                  required property var modelData
                  required property int index

                  objectName: "recentSearchRow"
                  width: (recentRowFlow.width
                    - recentRowFlow.spacing * (recentRowFlow.cols - 1))
                    / recentRowFlow.cols
                  height: 36

                  Rectangle {
                    anchors.fill: parent
                    anchors.leftMargin: Ui.s / 2
                    anchors.rightMargin: Ui.s / 2
                    radius: RoundingPolicy.radius
                    color: recentHover.hovered
                      ? Ui.tint("foreground_1", 0.07) : "transparent"
                  }

                  Icon {
                    anchors.left: parent.left
                    anchors.leftMargin: Ui.m
                    anchors.verticalCenter: parent.verticalCenter
                    name: "search"
                    size: 16
                    colorKey: "foreground_1"
                    opacity: 0.7
                  }
                  Text {
                    anchors.left: parent.left
                    anchors.leftMargin: Ui.m + 16 + Ui.s
                    anchors.right: parent.right
                    anchors.rightMargin: Ui.s / 2 + 28 + Ui.s
                    anchors.verticalCenter: parent.verticalCenter
                    text: String(recentRow.modelData.q ?? "")
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontM
                    elide: Text.ElideRight
                    maximumLineCount: 1
                  }
                  // Activation area under the remove button: it
                  // must declare first or it covers the x and
                  // every click on it submits the entry instead.
                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.ArrowCursor
                    onClicked: if (root.controller !== null)
                      root.controller.submitRecentSearch(recentRow.modelData)
                  }
                  IconButton {
                    anchors.right: parent.right
                    anchors.rightMargin: Ui.s / 2
                    anchors.verticalCenter: parent.verticalCenter
                    name: "xmark"
                    slotSize: 28
                    iconSize: 14
                    flat: true
                    takesFocus: false
                    tipText: "Remove search"
                    tipSide: "left"
                    onClicked: if (root.controller !== null)
                      root.controller.removeRecentSearch(recentRow.modelData)
                  }

                  HoverHandler {
                    id: recentHover
                    enabled: !VbContext.contextMenu.hoverBlocked
                  }
                }
              }
            }

            Flow {
              visible: recentSectionCol.tiles
              width: parent.width
              spacing: 14

              Repeater {
                model: recentSectionCol.entries

                delegate: Rectangle {
                  id: recentTile

                  required property var modelData
                  required property int index

                  objectName: "recentSearchTile"

                  function activate() {
                    if (root.controller !== null)
                      root.controller.submitRecentSearch(recentTile.modelData)
                  }

                  width: root.controller !== null && parent !== null
                    ? root.controller.cardWidthForWidth(parent.width) : 168
                  height: width
                  radius: RoundingPolicy.radius
                  color: Ui.solid("background_2")
                  border.width: 1
                  border.color: Ui.tint("foreground_0",
                    recentTileHover.hovered ? 0.30 : 0.12)
                  clip: true

                  Behavior on border.color {
                    enabled: MotionPolicy.enabled
                    ColorAnim { duration: Ui.fastMs; easing.type: Easing.OutCubic }
                  }

                  Column {
                    anchors.centerIn: parent
                    width: parent.width - 24
                    spacing: Ui.s

                    Icon {
                      anchors.horizontalCenter: parent.horizontalCenter
                      name: "search"
                      size: 28
                      colorKey: "foreground_1"
                      opacity: 0.7
                    }
                    Text {
                      width: parent.width
                      horizontalAlignment: Text.AlignHCenter
                      text: String(recentTile.modelData.q ?? "")
                      color: Ui.solid("foreground_0")
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontM
                      font.bold: true
                      wrapMode: Text.WordWrap
                      elide: Text.ElideRight
                      maximumLineCount: 3
                    }
                  }

                  HoverHandler {
                    id: recentTileHover
                    enabled: !VbContext.contextMenu.hoverBlocked
                  }
                  MouseArea {
                    objectName: "recentSearchTileArea"
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.ArrowCursor
                    onClicked: recentTile.activate()
                  }
                  IconButton {
                    anchors.right: parent.right
                    anchors.rightMargin: Ui.s
                    anchors.top: parent.top
                    anchors.topMargin: Ui.s
                    opacity: recentTileHover.hovered ? 1 : 0
                    Behavior on opacity {
                      enabled: MotionPolicy.enabled
                      NumberAnimation {
                        duration: Ui.fastMs
                        easing.type: Easing.OutCubic
                      }
                    }
                    name: "xmark"
                    slotSize: 24
                    iconSize: 12
                    flat: true
                    takesFocus: false
                    tipText: "Remove search"
                    tipSide: "left"
                    onClicked: if (root.controller !== null)
                      root.controller.removeRecentSearch(recentTile.modelData)
                  }
                }
              }
            }
          }
        }
        EmptyState {
          anchors.horizontalCenter: parent.horizontalCenter
          visible: root.controller !== null
            && root.controller.recentSearches.length > 0
            && root.controller.recentSectionsFor(
                 root.controller.searchType).length === 0
          iconName: "search"
          text: "No recent "
            + root.controller.searchTypeLabel(root.controller.searchType)
            + " searches"
        }
      }
    }

    // Type-ahead suggestions: the shared Dropdown list hanging off
    // the field (fit-anchored to its width), history entries first
    // (clock glyph), then live queries. History rows carry their
    // own remove ✕ in the overlay column aligned to the fit rows
    // (shown only while the list fits without scrolling).
    Dropdown {
      id: suggestDropdown

      z: 60
      anchorItem: searchField
      fitAnchor: true
      // The panel overlays the page: wheel travel it cannot use
      // falls through to the page boost instead of dying on the
      // panel's own list (All-mode scrolling felt dead under it).
      wheelFallthrough: true
      onWheelAtEdge: notches =>
        pageWheelBoost.scrollBy(0, 0, notches * suggestDropdown.rowHeight, 0, false)
      maxHeight: 560
      title: "Suggestions"
      listObjectName: "searchSuggestList"
      open: root.suggestVisible
      entries: {
        if (root.controller === null) return []
        const out = []
        const history = root.controller.suggestHistory ?? []
        for (let i = 0; i < history.length; i++) {
          out.push({ id: "hist:" + String(history[i].feedbackToken ?? i),
            label: String(history[i].query ?? ""), icon: "clock" })
        }
        const queries = root.controller.suggestQueries ?? []
        for (let i = 0; i < queries.length; i++)
          out.push({ id: "query:" + String(queries[i]),
            label: String(queries[i]), icon: "search" })
        return out
      }
      onActivated: entry => {
        if (root.controller !== null)
          root.controller.submitSuggestion(String(entry.label ?? ""))
      }
    }

    Column {
      visible: root.suggestVisible
        && suggestDropdown.entries.length <= 15
      anchors.left: searchField.right
      anchors.leftMargin: -32
      anchors.top: searchField.bottom
      anchors.topMargin: Ui.s + Ui.s + 3
      z: 61
      spacing: 1

      Repeater {
        model: root.controller !== null ? root.controller.suggestHistory : []

        delegate: Item {
          id: histRow

          required property var modelData
          required property int index

          width: 28
          height: 34

          IconButton {
            objectName: "suggestionRemoveButton"

            anchors.centerIn: parent
            name: "eraser"
            slotSize: 28
            iconSize: 14
            flat: true
            colorKey: "red"
            tipText: "Remove from history"
            tipSide: "bottom"
            onClicked: if (root.controller !== null)
              root.controller.suggestionRemove(
                String(histRow.modelData.feedbackToken ?? ""))
          }
        }
      }
    }

    EmptyState {
      anchors.fill: parent
      centerContent: true
      visible: root.controller !== null && root.controller.searchDone
        && !root.controller.searchLoading && root.controller.searchItems.length === 0
      iconName: "search"
      text: "No results found"
    }

    EmptyState {
      anchors.fill: parent
      centerContent: true
      visible: root.controller !== null && !root.controller.searchDone
        && !root.controller.searchLoading && !root.showRecents
      iconName: "search"
      text: "Search YT Music"
    }

    // Content-shaped skeleton for the active search mode: track
    // rows for Songs, card shelves for All — in place of the list,
    // gone the moment results land.
    Column {
      id: searchSkeleton

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      spacing: 0
      visible: root.controller !== null && root.controller.searchLoading
        && root.controller.searchItems.length === 0

      Column {
        width: parent.width
        visible: root.controller === null
          || root.controller.searchType === "songs"
          || root.controller.searchType === "videos"

        Repeater {
          model: 6

          delegate: TrackRowSkeleton {
            required property int index

            rowIndex: index
          }
        }
      }

      Column {
        width: parent.width
        spacing: 20
        visible: root.controller !== null
          && (root.controller.searchType === "all" || root.cardMode)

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
              pulseIndex: shelfCol.index * 4
            }
            Flow {
              width: parent.width
              spacing: 14

              Repeater {
                model: 4

                delegate: MediaCardSkeleton {
                  required property int index

                  cardIndex: shelfCol.index * 4 + index
                  cardWidth: root.controller !== null ? root.controller.cardWidthForWidth(parent.width) : 168
                }
              }
            }
            Column {
              width: parent.width
              spacing: 0

              Repeater {
                model: 3

                delegate: TrackRowSkeleton {
                  required property int index

                  rowIndex: shelfCol.index * 3 + index
                }
              }
            }
          }
        }
      }
    }
  }

  function _isTrackKind(item) {
    return item === null || item === undefined
      || String(item.kind ?? "track") === "track"
  }

  // Non-track rows name their kind unless the item carries a subtitle
  // or (album/playlist) a creator: an artist item's artist is itself,
  // so it would only repeat the title line above.
  // The top-result hero's type line: the kind word first ("Artist",
  // "Album",...), then whatever identifying facts the item carries
  // (its own subtitle when it already leads with the kind, else
  // artist/year). Never repeats the title.
  function _topResultTypeLine(item) {
    if (item === null || item === undefined) return ""
    const kind = String(item.kind ?? "track")
    const itemType = String(item.itemType ?? "")
    let label = kind
    if (kind === "artist") label = "Artist"
    else if (kind === "album")
      label = itemType === "single" ? "Single" : itemType === "ep" ? "EP" : "Album"
    else if (kind === "playlist") label = "Playlist"
    else if (kind === "podcast") label = "Podcast"
    else if (kind === "track") label = itemType === "video" ? "Video" : "Song"
    else label = kind.charAt(0).toUpperCase() + kind.slice(1)
    const subtitle = String(item.subtitle ?? "").trim()
    if (subtitle !== ""
        && subtitle.toLowerCase().indexOf(label.toLowerCase()) === 0)
      return subtitle
    const parts = [label]
    const seen = [label.toLowerCase(), String(item.title ?? "").toLowerCase()]
    const addPart = function(text) {
      const t = String(text ?? "").trim()
      if (t === "" || seen.indexOf(t.toLowerCase()) >= 0) return
      seen.push(t.toLowerCase())
      parts.push(t)
    }
    addPart(subtitle)
    addPart(String(item.artist ?? ""))
    if (Number(item.year ?? 0) > 0) addPart(String(item.year))
    return parts.join(" • ")
  }

  function _resultSubtitle(item) {
    if (item === null || item === undefined) return ""
    const subtitle = String(item.subtitle ?? "")
    if (subtitle !== "") return subtitle
    const kind = String(item.kind ?? "")
    if (kind === "artist") return kind
    const artist = String(item.artist ?? "")
    return artist !== "" ? artist : kind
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

  // The exact-match hero at the top of its All section: large art,
  // title, type line, and one primary action (Play a top song,
  // Open anything else). The section below keeps the entity's top
  // songs / remaining cards without repeating this item.
  component TopResultHero: Item {
    id: hero

    property var item: null
    property var playSiblings: []
    property string _artUrl: ""

    readonly property bool isTrack: hero.item !== null
      && String(hero.item.kind ?? "track") === "track"
    readonly property string typeLine: root._topResultTypeLine(hero.item)

    objectName: "searchTopResultHero"
    width: parent ? parent.width : 0
    height: 168

    function _ensureArt() {
      if (root.controller === null || hero.item === null) return
      const u = String(hero.item.artworkUrl ?? "")
      if (u === hero._artUrl) return
      if (hero._artUrl !== "")
        root.controller.releaseArtworkDemand(hero._artUrl, 256)
      hero._artUrl = u
      if (u !== "") root.controller.ensureArtwork(u, 256)
    }

    function _activate() {
      if (root.controller === null || hero.item === null) return
      root.controller.activateItem(hero.item, hero.playSiblings)
    }

    Component.onCompleted: hero._ensureArt()
    onItemChanged: hero._ensureArt()
    Component.onDestruction: {
      if (hero._artUrl !== "" && root.controller !== null)
        root.controller.releaseArtworkDemand(hero._artUrl, 256)
    }

    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.ArrowCursor
      onClicked: hero._activate()
    }

    Row {
      anchors.fill: parent
      spacing: Ui.l

      Rectangle {
        anchors.verticalCenter: parent.verticalCenter
        width: 160
        height: 160
        radius: RoundingPolicy.radius
        color: Ui.solid("background_2")
        clip: true

        Image {
          id: heroArt

          anchors.fill: parent
          asynchronous: true
          cache: true
          fillMode: Image.PreserveAspectCrop
          onStatusChanged: if (status === Image.Error
              && root.controller !== null && hero.item !== null)
            root.controller.invalidateArtwork(
              String(hero.item.artworkUrl ?? ""), 256)
          source: root.controller !== null && hero.item !== null
            ? root.controller.artworkSourceForUrl(
                String(hero.item.artworkUrl ?? ""), 256) : ""
        }
        Icon {
          anchors.centerIn: parent
          visible: heroArt.status !== Image.Ready
          name: !hero.isTrack && String(hero.item?.kind ?? "") === "artist"
            ? "music-artist"
            : !hero.isTrack && String(hero.item?.kind ?? "") === "album"
              ? "music-album"
              : hero.isTrack ? "music-track" : "list"
          size: 48
          colorKey: "foreground_1"
          opacity: 0.5
        }
      }

      Column {
        anchors.verticalCenter: parent.verticalCenter
        width: parent.width - 160 - Ui.l
        spacing: Ui.s

        Text {
          width: parent.width
          text: hero.typeLine
          color: Ui.tint("foreground_1", 0.55)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontS
          elide: Text.ElideRight
          maximumLineCount: 1
        }
        Text {
          width: parent.width
          text: hero.item !== null ? String(hero.item.title ?? "") : ""
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: 28
          font.bold: true
          elide: Text.ElideRight
          maximumLineCount: 1
        }
        Button {
          objectName: "searchTopResultAction"
          focusRing: false
          width: implicitWidth
          variant: "primary"
          label: hero.isTrack ? "Play" : "Open"
          icon: hero.isTrack ? "play" : "arrow-corner"
          enabled: root.controller !== null
          actionable: root.controller !== null
            && (!hero.isTrack || root.controller.canPlay)
          onClicked: hero._activate()
        }
      }
    }
  }

  // Search target chip: the shared Chip always paints a fill, which
  // makes selected indistinguishable — so these six are one
  // file-local component replicating Chip's metrics with the rule
  // the screenshot demands: unselected is a ghost (transparent
  // fill, subtle foreground border, muted icon/text), selected is
  // a solid accent fill with dark background_0 ink. Just above the
  // original chip proportions: 34px tall, 16px icon, Ui.fontS
  // label, Ui.s horizontal padding.
  component SearchTargetChip: Rectangle {
    id: chipRoot

    property string text: ""
    property string iconName: ""
    property bool selected: false
    property bool interactive: true

    signal clicked()

    readonly property color fillColor: chipRoot.selected
      ? Ui.solid("accent") : "transparent"

    implicitWidth: chipInnerRow.implicitWidth + 2 * Ui.s
    implicitHeight: 34
    radius: RoundingPolicy.radius
    color: chipRoot.fillColor
    border.width: 1
    border.color: chipRoot.selected ? Ui.solid("accent")
      : Ui.tint("foreground_1",
        chipArea.containsMouse && !VbContext.contextMenu.hoverBlocked
          ? 0.5 : 0.3)

    Behavior on color { ColorAnim {} }
    Behavior on border.color { ColorAnim {} }

    Row {
      id: chipInnerRow

      anchors.centerIn: parent
      spacing: Ui.s

      Icon {
        anchors.verticalCenter: parent.verticalCenter
        name: chipRoot.iconName
        size: 16
        colorKey: chipRoot.selected ? "background_0" : "foreground_1"
      }
      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: chipRoot.text
        color: chipRoot.selected ? Ui.solid("background_0")
          : Ui.tint("foreground_1", 0.75)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        font.bold: chipRoot.selected
        textFormat: Text.PlainText
      }
    }

    MouseArea {
      id: chipArea

      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.ArrowCursor
      onClicked: chipRoot.clicked()
    }
  }
}
