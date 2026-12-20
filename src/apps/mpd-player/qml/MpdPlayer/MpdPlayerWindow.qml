pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Music 1.0

// The MPD Player window. A plain collapsible rail (AudioSettings pattern:
// icon-only at rest, opens on hover over it, locked shut by the foot lock),
// content views built from the shared music kit (qs.common.music), a right
// queue panel hosting the shared QueuePanel, and the shared PlaybackBar.
// The holder is a plain QtObject, like Paint's: a Window
// declared inside an Item would become a surface inside that item instead
// of a native toplevel.
QtObject {
  id: root

  property var controller: null
  property var app: null
  // The facade's AppWindow surface, passed in on creation; `window` is the
  // same object as a plain Window for callers that only need that.
  property AppWindow surface: null
  readonly property Window window: root.surface

  readonly property int railW: 56
  readonly property int railOpenW: 196

  // Lightbox (enlarged artwork) state: one animated progress, per policy.
  property string expandedArtUrl: ""
  property real _artK: 0
  property string _pendingLightboxKey: ""

  function openLightbox(url) {
    if (url === "") return
    root.expandedArtUrl = url
    root._artK = 1
  }

  function closeLightbox() {
    root._artK = 0
    if (root._pendingLightboxKey !== "" && root.controller)
      root.controller.releaseArtworkDemand(root._pendingLightboxKey)
    root._pendingLightboxKey = ""
  }

  function openSongLightbox(song) {
    const c = root.controller
    if (!c || !song) return
    const key = c.artworkKeyForSong(song, 1200)
    const url = c.cachedArtwork(key)
    if (url !== "") {
      root.openLightbox(url)
      return
    }
    if (root._pendingLightboxKey === key) return
    root._pendingLightboxKey = key
    c.ensureSongArtwork(song, 1200)
  }

  function openAlbumLightbox(album, artist) {
    const c = root.controller
    if (!c || album === "") return
    const key = c.artworkKeyForAlbum(album, artist, 1200)
    const url = c.cachedArtwork(key)
    if (url !== "") {
      root.openLightbox(url)
      return
    }
    if (root._pendingLightboxKey === key) return
    root._pendingLightboxKey = key
    c.ensureAlbumArtwork(album, artist, 1200)
  }

  property bool focusSearchWanted: false

  property var _savedScrollY: ({})
  property var _savedScrollId: ({})

  // Scroll identity reads through either model kind: plain arrays
  // (legacy views) and the controller's incremental ListModels
  // (whose rows carry the song under the modelData role).
  function _modelItem(list, idx) {
    const m = list ? list.model : null
    if (!m || idx < 0) return null
    if (typeof m.get === "function") {
      const o = m.get(idx)
      return o !== null && o !== undefined ? (o.modelData ?? o) : null
    }
    return m[idx] ?? null
  }

  function _modelCount(list) {
    const m = list ? list.model : null
    if (!m) return 0
    return typeof m.count === "number" ? m.count : (m.length ?? 0)
  }

  function _saveScrollById(list, key) {
    const idx = list.indexAt(0, list.contentY + 2)
    if (idx >= 0 && idx < root._modelCount(list)) {
      const song = root._modelItem(list, idx)
      const ident = String(song?.file ?? "") + "|" + String(song?.id ?? "")
      if (ident !== "|") root._savedScrollId[key] = ident
    }
    root._savedScrollY[key] = list.contentY
  }

  function _restoreScrollById(list, key) {
    const ident = root._savedScrollId[key]
    if (ident) {
      const count = root._modelCount(list)
      for (let i = 0; i < count; i++) {
        const song = root._modelItem(list, i)
        if (String(song?.file ?? "") + "|" + String(song?.id ?? "") === ident) {
          list.positionViewAtIndex(i, ListView.Beginning)
          return
        }
      }
    }
    list.contentY = root._savedScrollY[key] ?? 0
  }

  property var _menuSong: null
  property string _menuContext: "search"

  function requestClose() {
    if (root.controller !== null && root.controller !== undefined
        && typeof root.controller.requestQuit === "function")
      root.controller.requestQuit()
    else if (typeof app !== "undefined" && app !== null)
      app.hide()
    return true
  }

  function trackMenuEntries(song, context) {
    const entries = [
      { label: "Play", icon: "play", payload: { action: "play", song: song } },
      { label: "Play next", icon: "skip-forward", payload: { action: "playNext", song: song } },
      { separator: true },
      { label: "Add to queue", icon: "plus", payload: { action: "addQueue", song: song } }
    ]
    if (context === "queue") {
      entries.push({ label: "Move up", icon: "arrow", payload: { action: "moveUp", song: song } })
      entries.push({ label: "Move down", icon: "arrow-down", payload: { action: "moveDown", song: song } })
      entries.push({ separator: true })
      entries.push({ label: "Remove from queue", icon: "remove", payload: { action: "remove", song: song } })
    }
    const album = root.controller ? root.controller.songAlbum(song) : ""
    const artist = root.controller ? root.controller.songArtist(song) : ""
    if (album !== "") {
      entries.push({ separator: true })
      entries.push({ label: "Go to album", icon: "music-album",
        payload: { action: "openAlbum", value: album } })
    }
    if (artist !== "") {
      entries.push({ label: "Go to artist", icon: "music-artist",
        payload: { action: "openArtist", value: artist } })
      entries.push({ label: "Search artist", icon: "search",
        payload: { action: "searchArtist", value: artist } })
    }
    return entries
  }

  function runTrackAction(action, song, value) {
    const c = root.controller
    if (c === null) return
    if (action === "play") {
      if (root._menuContext === "queue") c.playQueueSong(song)
      else c.playSong(song)
    } else if (action === "playNext") c.playNextSong(song)
    else if (action === "addQueue") c.addToQueue(song)
    else if (action === "remove") c.removeQueueSong(song)
    else if (action === "moveUp") c.moveQueueSong(song, -1)
    else if (action === "moveDown") c.moveQueueSong(song, 1)
    else if (action === "openAlbum") c.openAlbum(value)
    else if (action === "openArtist") c.openArtist(value)
    else if (action === "searchArtist") c.searchArtist(value)
  }

  function openTrackMenu(song, context, item, x, y) {
    root._menuSong = song
    root._menuContext = context
    trackMenu.entries = root.trackMenuEntries(song, context)
    trackMenu.point = content.mapFromItem(item, Qt.point(x, y))
    trackMenu.open = true
  }

  function fmtDuration(seconds) {
    return controller ? controller.fmtTime(seconds) : "0:00"
  }

  function collectionTotalSec(songs) {
    let total = 0
    const list = songs ?? []
    for (let i = 0; i < list.length; i++)
      total += Number(list[i].duration ?? 0) || Number(list[i].time ?? 0) || 0
    return total
  }

  Behavior on _artK {
    enabled: MotionPolicy.enabled
    Glide { ms: Ui.normalMs }
  }

  // The player's content tree. The real Window is the facade's lightweight
  // AppWindow surface (it maps at once with loading chrome while this file
  // compiles); the content parents itself into that surface and fades in
  // with the surface's cold-content opacity.
  property Item contentRoot: Item {
    id: content

    parent: root.surface ? root.surface.contentItem : null
    opacity: root.surface ? root.surface.contentOpacity : 1

    // Mouse side buttons: back/forward through the view history.
    // Declared first (bottom of the stack): controls above accept only
    // the buttons they own, so extra-button presses fall through here.
    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.ExtraButton1 | Qt.ExtraButton2
      onClicked: mouse => {
        if (!root.controller) return
        if (mouse.button === Qt.ExtraButton1) root.controller.goBack()
        else if (mouse.button === Qt.ExtraButton2) root.controller.goForward()
      }
    }

    anchors.fill: parent
    focus: true

    // Space is the player's: transport buttons opt out of click focus, a
    // focused text field consumes its own space, and the seek lane owns
    // its arrows while focused.
    Keys.onPressed: event => {
      const c = root.controller
      if (c === null) return
      if (event.key === Qt.Key_Escape) {
        if (trackMenu.open) {
          trackMenu.close()
          event.accepted = true
          return
        }
        if (root._artK > 0) {
          root.closeLightbox()
          event.accepted = true
          return
        }
        if (c.lyricsVisible) {
          c.closeLyrics()
          event.accepted = true
          return
        }
        if (c.canGoBack) {
          c.goBack()
          event.accepted = true
          return
        }
        return
      }
      if (event.key === Qt.Key_Space && event.modifiers === Qt.NoModifier) {
        c.togglePlay()
        event.accepted = true
        return
      }
      if (event.key === Qt.Key_Left || event.key === Qt.Key_Right) {
        const dir = event.key === Qt.Key_Left ? -1 : 1
        if ((event.modifiers & Qt.ControlModifier) !== 0) {
          if (dir < 0) c.previousTrack()
          else c.nextTrack()
        } else if ((event.modifiers & Qt.ShiftModifier) !== 0) {
          c.seekTo(c.position + dir * 10)
        } else if (event.modifiers === Qt.NoModifier) {
          c.seekTo(c.position + dir * 5)
        } else {
          return
        }
        event.accepted = true
        return
      }
      if ((event.modifiers & Qt.ControlModifier) !== 0 && event.key === Qt.Key_F) {
        c.setView("search")
        root.focusSearchWanted = true
        event.accepted = true
        return
      }
      if ((event.modifiers & Qt.ControlModifier) !== 0 && event.key === Qt.Key_L) {
        c.toggleLyrics()
        event.accepted = true
      }
    }

    // ---------- center column (body keeps the collapsed rail's width) ----------
    Item {
      id: centerColumn

      enabled: root._artK <= 0.01
      anchors.left: parent.left
      anchors.leftMargin: root.railW
      anchors.right: parent.right
      // Pinned-open panel squeezes the centre; the hover peek (and the
      // closed strip) overlay it instead of reflowing it.
      anchors.rightMargin: root.panelShown ? rightPanel.width : 28
      anchors.top: parent.top
      anchors.bottom: playerBar.top


      Rectangle {
        id: banner

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        height: root.controller && !root.controller.connected ? 40 : 0
        visible: height > 0
        color: Ui.tint("red", 0.10)

        Row {
          anchors.fill: parent
          anchors.margins: Ui.m
          spacing: Ui.m

          Icon {
            anchors.verticalCenter: parent.verticalCenter
            name: "warning"
            size: 15
            colorKey: "red"
          }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            width: parent.width - 240
            text: root.controller && root.controller.connectionError !== ""
              ? root.controller.connectionError
              : "Not connected to MPD"
            color: Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            elide: Text.ElideRight
          }
          Button {
            anchors.verticalCenter: parent.verticalCenter
            width: implicitWidth
            label: "Reconnect"
            onClicked: root.controller.reconnectServer()
          }
          Button {
            anchors.verticalCenter: parent.verticalCenter
            width: implicitWidth
            variant: "ghost"
            label: "Settings"
            onClicked: root.controller.setView("settings")
          }
        }
      }

      // Library index still building: everything works through the
      // MPD fallback meanwhile, so this is only a quiet hint.
      Text {
        anchors.right: parent.right
        anchors.top: banner.bottom
        anchors.rightMargin: 24
        anchors.topMargin: Ui.s
        z: 5
        visible: root.controller && root.controller.libraryStatus?.building === true
          && !root.controller.libraryIndexed
        text: "Indexing library…"
        color: Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }

      // Views fade in through one shared progress (the AudioSettings
      // pattern): the switch commits first, then the incoming view
      // tweens from 0 on this one value, so every layer in the host
      // shares a single fade clock.
      Item {
        id: viewHost

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: banner.bottom
        anchors.bottom: parent.bottom
        clip: true

        property real _viewK: 1
        property bool _fadePending: false
        opacity: _viewK
        transform: Translate { y: 10 * (1 - viewHost._viewK) }

        NumberAnimation {
          id: viewFadeIn

          target: viewHost
          property: "_viewK"
          from: 0
          to: 1
          duration: MotionPolicy.duration(Ui.fastMs)
          easing.type: Easing.OutCubic
        }

        // Fade in only once the incoming view's Loader reports Ready
        // (the view Loaders are asynchronous, so construction never
        // blocks the switch turn).
        function _maybeFadeIn() {
          if (!_fadePending || _viewK >= 1) return
          const c = root.controller
          if (!c) return
          let ready = true
          if (c.view === "home") ready = homeLoader.status === Loader.Ready
          else if (c.view === "search") ready = searchLoader.status === Loader.Ready
          else if (c.view === "library") ready = libraryLoader.status === Loader.Ready
          else if (c.view === "collection") ready = collectionLoader.status === Loader.Ready
          else if (c.view === "folders") ready = foldersLoader.status === Loader.Ready
          else if (c.view === "playlists") ready = playlistsLoader.status === Loader.Ready
          else if (c.view === "settings") ready = settingsLoader.status === Loader.Ready
          if (!ready) return
          _fadePending = false
          viewFadeIn.restart()
        }

        Connections {
          target: root.controller
          function onViewChanged() {
            // Leaving Search retires a not-yet-consumed Ctrl+F focus
            // request instead of letting it grab focus on a later
            // natural entry into the view.
            if (root.controller && root.controller.view !== "search")
              root.focusSearchWanted = false
            if (!MotionPolicy.enabled) {
              viewHost._viewK = 1
              viewHost._fadePending = false
              return
            }
            viewHost._viewK = 0
            viewHost._fadePending = true
            viewHost._maybeFadeIn()
          }
        }

        // ---- home ----
        Loader {
          id: homeLoader

          anchors.fill: parent
          asynchronous: true
          onStatusChanged: viewHost._maybeFadeIn()
          active: root.controller && root.controller.view === "home"
          sourceComponent: homeComponent
        }
        Component {
          id: homeComponent

        Item {
          anchors.fill: parent

          Flickable {
          id: homeFlick
          interactive: false
          Component.onCompleted: contentY = root._savedScrollY["home"] ?? 0
          onContentYChanged: root._savedScrollY["home"] = contentY

          anchors.fill: parent
          visible: root.controller && root.controller.view === "home"
          clip: true
          boundsBehavior: Flickable.StopAtBounds
          contentHeight: homeColumn.implicitHeight + 32

          Column {
            id: homeColumn

            x: 24
            y: 8
            width: parent.width - 48
            spacing: 20

            Row {
              width: parent.width
              spacing: 24
              visible: root.controller
                && (root.controller.recentTracks.length > 0
                  || root.controller.recentlyPlayed.length > 0)

              Column {
                width: root.controller && root.controller.recentTracks.length > 0
                  && root.controller.recentlyPlayed.length > 0
                  ? (parent.width - 24) / 2 : parent.width
                spacing: 8

                SectionHeading {
                  title: "Recently Added"
                  titleSize: 20
                  visible: root.controller && root.controller.recentTracks.length > 0
                }

                Repeater {
                  model: root.controller ? root.controller.recentTracks : []

                  delegate: TrackRow {
                    width: parent ? parent.width : 0
                    adapter: root.controller
                    singleClickActivates: false
                    doubleClickActivates: true
                    hoverPlayButton: true
                    showAddToQueueButton: true
                    showMoreButton: true
                    onMenuRequested: (item, anchor, x, y) =>
                      root.openTrackMenu(item?.song ?? item, "home", anchor, x, y)
                    onAddToQueueRequested: track =>
                      root.controller.addToQueue(track?.song ?? track)
                  }
                }
              }

              Column {
                width: root.controller && root.controller.recentTracks.length > 0
                  && root.controller.recentlyPlayed.length > 0
                  ? (parent.width - 24) / 2 : parent.width
                spacing: 8

                SectionHeading {
                  title: "Recently Played"
                  titleSize: 20
                  visible: root.controller && root.controller.recentlyPlayed.length > 0
                }

                Repeater {
                  model: root.controller ? root.controller.recentlyPlayed : []

                  delegate: TrackRow {
                    width: parent ? parent.width : 0
                    adapter: root.controller
                    singleClickActivates: false
                    doubleClickActivates: true
                    hoverPlayButton: true
                    showAddToQueueButton: true
                    showMoreButton: true
                    onMenuRequested: (item, anchor, x, y) =>
                      root.openTrackMenu(item?.song ?? item, "home", anchor, x, y)
                    onAddToQueueRequested: track =>
                      root.controller.addToQueue(track?.song ?? track)
                  }
                }
              }
            }

            Grid {
              visible: root.controller && root.controller.albums.length > 0
              width: parent.width
              columns: 4
              spacing: 12

              Repeater {
                model: root.controller ? root.controller.homeQuickAlbums : []

                delegate: MediaCard {
                  adapter: root.controller
                  cardWidth: (homeColumn.width - 36) / 4
                  showPlayButton: true
                }
              }
            }

            SectionHeading {
              title: "Albums"
              titleSize: 20
              visible: root.controller && root.controller.albums.length > 0
            }

            Grid {
              visible: root.controller && root.controller.albums.length > 0
              width: parent.width
              columns: Math.max(1, Math.floor(width / 176))
              spacing: 16

              Repeater {
                model: root.controller ? root.controller.homeAlbumEntries : []

                delegate: MediaCard {
                  adapter: root.controller
                  cardWidth: 160
                  showPlayButton: true
                }
              }
            }

            SectionHeading {
              title: "Artists"
              titleSize: 20
              visible: root.controller && root.controller.artists.length > 0
            }

            Grid {
              visible: root.controller && root.controller.artists.length > 0
              width: parent.width
              columns: Math.max(1, Math.floor(width / 140))
              spacing: 16

              Repeater {
                model: root.controller ? root.controller.homeArtistItems : []

                delegate: MediaCard {
                  adapter: root.controller
                  cardWidth: 124
                  round: true
                  initialFallback: true
                }
              }
            }

            SectionHeading {
              title: "Genres"
              titleSize: 20
              visible: root.controller && root.controller.genres.length > 0
            }

            Flow {
              visible: root.controller && root.controller.genres.length > 0
              width: parent.width
              spacing: 8

              Repeater {
                model: root.controller ? root.controller.homeGenreNames : []

                delegate: Button {
                  required property string modelData
                  width: implicitWidth
                  label: modelData
                  onClicked: root.controller.openGenre(modelData)
                }
              }
            }

            EmptyState {
              anchors.horizontalCenter: parent.horizontalCenter
              visible: root.controller && root.controller.connected
                && root.controller.albums.length === 0
                && root.controller.artists.length === 0
              iconName: "music"
              text: "No music found yet. Update the database in Settings."
            }
          }

        }

                    WheelBoost { scrollTarget: homeFlick }

                    ScrollBar {
          flickable: homeFlick
          anchors.right: parent.right
          anchors.rightMargin: 1
          anchors.top: parent.top
          anchors.topMargin: 8
          anchors.bottom: parent.bottom
          anchors.bottomMargin: 8
          thickness: 3
        }
        }
        }



        // ---- search ----
        Loader {
          id: searchLoader

          anchors.fill: parent
          asynchronous: true
          onStatusChanged: viewHost._maybeFadeIn()
          active: root.controller && root.controller.view === "search"
          sourceComponent: searchComponent
        }
        Component {
          id: searchComponent

        Item {
          // The Ctrl+F edge may already have fired before this async
          // view existed: check the latch on completion as well as on
          // the change edge (which covers Ctrl+F while already here).
          Component.onCompleted: {
            if (root.focusSearchWanted) { searchField.grabFocus(); root.focusSearchWanted = false }
          }
          Connections {
            target: root
            function onFocusSearchWantedChanged() {
              if (root.focusSearchWanted) { searchField.grabFocus(); root.focusSearchWanted = false }
            }
          }
          anchors.fill: parent
          visible: root.controller && root.controller.view === "search"

          InputField {
            id: searchField

            anchors.left: parent.left
            anchors.top: parent.top
            anchors.margins: 24

            width: Math.min(560, parent.width)
            height: 44
            placeholder: "Search tracks, artists, albums..."
            inputRole: "search"
            value: root.controller ? root.controller.searchQuery : ""
            onEdited: function(text) {
              root.controller.editSearchQuery(text)
              searchDebounce.restart()
            }
            onAccepted: function() { root.controller.runSearch() }
          }

          Timer {
            id: searchDebounce
            interval: 300
            repeat: false
            onTriggered: root.controller.runSearch()
          }

          Row {
            id: searchChips

            anchors.left: parent.left
            anchors.top: searchField.bottom
            anchors.leftMargin: 24
            anchors.topMargin: Ui.l
            spacing: Ui.s

            Repeater {
              model: [
                { v: "any", label: "All" },
                { v: "artist", label: "Artist" },
                { v: "album", label: "Album" },
                { v: "title", label: "Title" },
                { v: "genre", label: "Genre" },
                { v: "composer", label: "Composer" }
              ]

              delegate: Button {
                required property var modelData
                width: implicitWidth
                label: modelData.label
                variant: "outline"
                selected: root.controller && root.controller.searchTag === modelData.v
                onClicked: root.controller.selectSearchTag(modelData.v)
              }
            }

            Button {
              width: implicitWidth
              label: "Advanced"
              variant: "ghost"
              selected: searchAdvanced.visible
              onClicked: searchAdvanced.visible = !searchAdvanced.visible
            }
          }

          Row {
            id: searchAdvanced

            anchors.left: parent.left
            anchors.top: searchChips.bottom
            anchors.leftMargin: 24
            anchors.topMargin: Ui.l
            visible: false
            height: visible ? implicitHeight : 0
            clip: true
            spacing: Ui.s
            width: parent.width - 48

            InputField {
              id: searchExprField
              width: Math.min(520, parent.width - 120)
              inputRole: "filter"
              filterIconAlways: true
              placeholder: "Filter expression, e.g. (artist contains 'Beatles')"
              onAccepted: function(text) { root.controller.runSearchExpression(text) }
            }
            Button {
              width: implicitWidth
              label: "Run"
              variant: "primary"
              onClicked: root.controller.runSearchExpression(searchExprField.text)
            }
          }

          DetailsHeader {
            id: searchHeaderAnchor

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.top: searchAdvanced.visible ? searchAdvanced.bottom : searchChips.bottom
            anchors.topMargin: Ui.l + (searchAdvanced.visible ? Ui.l : 0)
            height: visible ? 24 : 0
            clip: true
            adapter: root.controller
            tracks: root.controller ? root.controller.searchResults : []
            sortColumn: root.controller ? root.controller.sortKey : ""
            sortDescending: root.controller ? !root.controller.sortAsc : false
            visible: root.controller && root.controller.searchDone
              && !root.controller.searchEntityMode
            onSortRequested: function(column) {
              if (root.controller)
                root.controller.setSort(column === "index" ? "pos" : column)
            }
          }

          Text {
            anchors.right: parent.right
            anchors.rightMargin: 24
            anchors.verticalCenter: searchChips.verticalCenter
            visible: root.controller && root.controller.searchDone
              && !root.controller.searchEntityMode
            text: root.controller
              ? (root.controller.searchTotal >= 0
                  ? root.controller.searchTotal + " results"
                  : root.controller.searchResults.length + " results") : ""
            color: Ui.tint("foreground_1", 0.5)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }

          Item {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.bottomMargin: 24
            anchors.top: searchHeaderAnchor.bottom
            anchors.topMargin: Ui.s

            WheelBoost { scrollTarget: searchList }

            ListView {
              id: searchList
              interactive: false
              Component.onCompleted: contentY = root._savedScrollY["searchList"] ?? 0
              onContentYChanged: root._savedScrollY["searchList"] = contentY

              anchors.fill: parent
              anchors.rightMargin: searchScrollBar.insetNeeded
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 600
              model: root.controller && !root.controller.searchEntityMode
                ? root.controller.searchModel : []
              footer: Item {
                width: parent ? parent.width : 0
                height: searchMoreButton.visible ? 48 : 0

                Button {
                  id: searchMoreButton

                  anchors.centerIn: parent
                  width: implicitWidth
                  label: "Load more"
                  visible: root.controller && root.controller.searchDone
                    && root.controller.searchHasMore
                  onClicked: root.controller.loadMoreSearch()
                }
              }

              delegate: TrackRow {
                width: parent ? parent.width : 0
                adapter: root.controller
                detailsMode: true
                siblings: root.controller ? root.controller.searchResults : []
                showAddToQueueButton: true
                showMoreButton: true
                onMenuRequested: (item, anchor, x, y) =>
                  root.openTrackMenu(item?.song ?? item, "search", anchor, x, y)
                onAddToQueueRequested: track =>
                  root.controller.addToQueue(track?.song ?? track)
              }
            }

            WheelBoost { scrollTarget: searchEntityList }

            ListView {
              id: searchEntityList

              anchors.fill: parent
              anchors.rightMargin: searchScrollBar.insetNeeded
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 600
              model: root.controller && root.controller.searchEntityMode
                ? root.controller.displaySearchEntities : []

              delegate: Item {
                id: entityRow

                required property string modelData
                required property int index

                width: parent ? parent.width : 0
                height: 52

                Rectangle {
                  anchors.fill: parent
                  color: entityRowArea.containsMouse ? Ui.tint("foreground_1", 0.07)
                    : (entityRow.index % 2 === 0 ? Ui.tint("foreground_1", 0.045) : "transparent")
                }

                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Ui.m
                  anchors.rightMargin: Ui.xl
                  spacing: Ui.m

                  Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: 40
                    height: 40
                    radius: root.controller && root.controller.searchTag === "album"
                      ? RoundingPolicy.radius : 20
                    color: Ui.solid("background_2")
                    clip: true

                    ArtImage {
                      anchors.fill: parent
                      adapter: root.controller
                      visible: root.controller.searchTag === "album"
                      album: root.controller.searchTag === "album" ? modelData : ""
                      albumArtist: ""
                      edge: 80
                    }
                    Text {
                      anchors.centerIn: parent
                      visible: !(root.controller && root.controller.searchTag === "album")
                      text: (modelData.charAt(0) ?? "?").toUpperCase()
                      color: Ui.solid("foreground_0")
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontL
                      font.bold: true
                    }
                  }

                  Text {
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width - 220
                    text: modelData
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontM
                    elide: Text.ElideRight
                  }
                  Text {
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.controller.searchTag === "artist" ? "Artist"
                      : root.controller.searchTag === "album" ? "Album" : "Genre"
                    color: Ui.tint("foreground_1", 0.55)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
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
                  id: entityRowArea

                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.controller.openSearchEntity(modelData)
                }
              }
            }

            ScrollBar {
              id: searchScrollBar

              flickable: root.controller && root.controller.searchEntityMode
                ? searchEntityList : searchList
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: parent.top
              anchors.topMargin: 8
              anchors.bottom: parent.bottom
              anchors.bottomMargin: 8
              thickness: 3
            }

            EmptyState {
              anchors.fill: parent
              visible: root.controller && root.controller.searchDone
                && (root.controller.searchEntityMode
                    ? root.controller.displaySearchEntities.length === 0
                    : root.controller.searchResults.length === 0)
              centerContent: true
              iconName: "search"
              text: "No results found"
            }

            EmptyState {
              anchors.fill: parent
              visible: root.controller && !root.controller.searchEntityMode
                && !root.controller.searchDone
                && !root.controller.searchLoading
              centerContent: true
              iconName: "search"
              text: "Search your library"
            }

            BusySpinner {
              anchors.centerIn: parent
              visible: root.controller && root.controller.searchLoading
                && root.controller.searchResults.length === 0
              running: visible
            }
          }
        }
        }

        // ---- library ----
        Loader {
          id: libraryLoader

          anchors.fill: parent
          asynchronous: true
          onStatusChanged: viewHost._maybeFadeIn()
          active: root.controller && root.controller.view === "library"
          sourceComponent: libraryComponent
        }
        Component {
          id: libraryComponent

        Item {
          anchors.fill: parent
          visible: root.controller && root.controller.view === "library"

          Row {
            id: libraryTopRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: 24
            spacing: Ui.m

            InputField {
              id: librarySearchField

              anchors.verticalCenter: parent.verticalCenter
              width: 240
              inputRole: "search"
              placeholder: root.controller ? root.libraryPlaceholder(root.controller.libraryMode) : ""
              value: root.controller ? root.libraryQuery(root.controller.libraryMode) : ""
              onEdited: function(text) {
                root.setLibraryQuery(text)
                if (root.controller.libraryMode === "tracks")
                  libraryTrackDebounce.restart()
              }
              onAccepted: function() {
                if (root.controller.libraryMode === "tracks")
                  root.controller.runLibraryTrackSearch()
              }
            }

Text {
            anchors.verticalCenter: parent.verticalCenter
            visible: root.controller && root.controller.libraryMode === "tracks"
            text: {
              const c = root.controller
              if (!c) return ""
              const total = c.libraryTrackQuery.trim() !== ""
                ? c.libraryTrackTotal : c.libraryTracksTotal
              return total >= 0 ? total + " tracks" : ""
            }
            color: Ui.tint("foreground_1", 0.5)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontS
          }

            Timer {
              id: libraryTrackDebounce
              interval: 300
              repeat: false
              onTriggered: root.controller.runLibraryTrackSearch()
            }
          }

          DetailsHeader {
            id: libraryHeader

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: libraryTopRow.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.topMargin: Ui.l
            height: visible ? 24 : 0
            clip: true
            adapter: root.controller
            tracks: root.controller
              ? (root.controller.libraryTrackQuery.trim() !== ""
                  ? root.controller.libraryTrackResults
                  : root.controller.libraryTracks) : []
            sortColumn: root.controller ? root.controller.sortKey : ""
            sortDescending: root.controller ? !root.controller.sortAsc : false
            visible: root.controller && root.controller.libraryMode === "tracks"
            onSortRequested: function(column) {
              if (root.controller)
                root.controller.setSort(column === "index" ? "pos" : column)
            }
          }


          Item {
            id: libraryBody

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.bottomMargin: 24
            anchors.top: libraryHeader.bottom
            anchors.topMargin: Ui.s

            WheelBoost {
              scrollTarget: root.controller && root.controller.libraryMode === "albums" ? libraryAlbumsGrid
                : root.controller && root.controller.libraryMode === "artists" ? libraryArtistsList
                : root.controller && root.controller.libraryMode === "genres" ? libraryGenresList
                : libraryTracksList
            }

            ListView {
              id: libraryTracksList
              interactive: false
              Component.onCompleted: root._restoreScrollById(libraryTracksList, "libraryTracksList")
              onContentYChanged: root._saveScrollById(libraryTracksList, "libraryTracksList")

              anchors.fill: parent
              anchors.rightMargin: libraryScrollBar.insetNeeded
              visible: root.controller && root.controller.libraryMode === "tracks"
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 600
              model: {
                const c = root.controller
                if (!c) return []
                return c.libraryTrackQuery.trim() !== ""
                  ? c.libraryTrackSearchModel : c.libraryTracksModel
              }
              footer: Item {
                width: parent ? parent.width : 0
                height: libraryMoreButton.visible ? 48 : 0

                Button {
                  id: libraryMoreButton

                  anchors.centerIn: parent
                  width: implicitWidth
                  label: "Load more"
                  visible: root.libraryMoreVisible()
                  onClicked: root.libraryLoadMore()
                }
              }

              delegate: TrackRow {
                width: parent ? parent.width : 0
                adapter: root.controller
                detailsMode: true
                siblings: root.controller
                  ? (root.controller.libraryTrackQuery.trim() !== ""
                      ? root.controller.libraryTrackResults
                      : root.controller.libraryTracks) : []
                showAddToQueueButton: true
                showMoreButton: true
                onMenuRequested: (item, anchor, x, y) =>
                  root.openTrackMenu(item?.song ?? item, "library", anchor, x, y)
                onAddToQueueRequested: track =>
                  root.controller.addToQueue(track?.song ?? track)
              }
            }

            ScrollBar {
              id: libraryScrollBar

              flickable: libraryTracksList
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: parent.top
              anchors.topMargin: 8
              anchors.bottom: parent.bottom
              anchors.bottomMargin: 8
              thickness: 3
              visible: root.controller && root.controller.libraryMode === "tracks"
            }

            GridView {
              id: libraryAlbumsGrid
              interactive: false
              anchors.fill: parent
              anchors.rightMargin: libraryAlbumsScrollBar.insetNeeded
              visible: root.controller && root.controller.libraryMode === "albums"
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 400
              cellWidth: 176
              cellHeight: 216
              model: root.controller ? root.controller.filteredAlbumEntries : []

              delegate: MediaCard {
                adapter: root.controller
                cardWidth: 160
                showPlayButton: true
              }
            }

            ScrollBar {
              id: libraryAlbumsScrollBar

              flickable: libraryAlbumsGrid
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: libraryAlbumsGrid.top
              anchors.topMargin: 8
              anchors.bottom: libraryAlbumsGrid.bottom
              anchors.bottomMargin: 8
              thickness: 3
              visible: root.controller && root.controller.libraryMode === "albums"
            }

            ListView {
              id: libraryArtistsList
              interactive: false
              Component.onCompleted: contentY = root._savedScrollY["libraryArtistsList"] ?? 0
              onContentYChanged: root._savedScrollY["libraryArtistsList"] = contentY

              anchors.fill: parent
              anchors.rightMargin: libraryArtistScrollBar.insetNeeded
              visible: root.controller && root.controller.libraryMode === "artists"
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 400
              model: root.controller ? root.controller.filteredArtistEntries : []

              delegate: Item {
                id: artistRow

                required property var modelData
                required property int index
                readonly property string artistName: String(modelData?.name ?? modelData ?? "")

                width: parent ? parent.width : 0
                height: 52

                Rectangle {
                  anchors.fill: parent
                  color: artistRowArea.containsMouse ? Ui.tint("foreground_1", 0.07)
                    : (artistRow.index % 2 === 0 ? Ui.tint("foreground_1", 0.045) : "transparent")
                }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Ui.m
                  anchors.rightMargin: Ui.xl
                  spacing: Ui.m

                  Rectangle {
                    anchors.verticalCenter: parent.verticalCenter
                    width: 36
                    height: 36
                    radius: 18
                    color: Ui.solid("background_2")

                    Text {
                      anchors.centerIn: parent
                      text: (artistRow.artistName.charAt(0) ?? "").toUpperCase()
                      color: Ui.solid("foreground_0")
                      font.family: Ui.fontFamily
                      font.pixelSize: Ui.fontL
                      font.bold: true
                    }
                  }
                  Text {
                    anchors.verticalCenter: parent.verticalCenter
                    text: artistRow.artistName
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontM
                    elide: Text.ElideRight
                  }
                }
                MouseArea {
                  id: artistRowArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.controller.openArtist(artistRow.artistName)
                }
              }
            }

            ScrollBar {
              id: libraryArtistScrollBar

              flickable: libraryArtistsList
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: parent.top
              anchors.topMargin: 8
              anchors.bottom: parent.bottom
              anchors.bottomMargin: 8
              thickness: 3
              visible: root.controller && root.controller.libraryMode === "artists"
            }

            ListView {
              id: libraryGenresList
              interactive: false
              Component.onCompleted: contentY = root._savedScrollY["libraryGenresList"] ?? 0
              onContentYChanged: root._savedScrollY["libraryGenresList"] = contentY

              anchors.fill: parent
              anchors.rightMargin: libraryGenreScrollBar.insetNeeded
              visible: root.controller && root.controller.libraryMode === "genres"
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 400
              model: root.controller ? root.controller.filteredGenreEntries : []

              delegate: Item {
                id: genreRow

                required property var modelData
                required property int index
                readonly property string genreName: String(modelData?.name ?? modelData ?? "")

                width: parent ? parent.width : 0
                height: 44

                Rectangle {
                  anchors.fill: parent
                  color: genreRowArea.containsMouse ? Ui.tint("foreground_1", 0.07)
                    : (genreRow.index % 2 === 0 ? Ui.tint("foreground_1", 0.045) : "transparent")
                }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Ui.m
                  anchors.rightMargin: Ui.xl
                  spacing: Ui.m

                  Icon {
                    anchors.verticalCenter: parent.verticalCenter
                    name: "grid"
                    size: 16
                    colorKey: "foreground_1"
                  }
                  Text {
                    anchors.verticalCenter: parent.verticalCenter
                    text: genreRow.genreName
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontM
                    elide: Text.ElideRight
                  }
                }
                MouseArea {
                  id: genreRowArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.controller.openGenre(genreRow.genreName)
                }
              }
            }

            ScrollBar {
              id: libraryGenreScrollBar

              flickable: libraryGenresList
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: parent.top
              anchors.topMargin: 8
              anchors.bottom: parent.bottom
              anchors.bottomMargin: 8
              thickness: 3
              visible: root.controller && root.controller.libraryMode === "genres"
            }

            EmptyState {
              anchors.fill: parent
              visible: root.controller && root.controller.connected
                && ((root.controller.libraryMode === "tracks"
                    && root.controller.libraryTrackQuery.trim() !== ""
                    && root.controller.libraryTrackSearchDone
                    && root.controller.libraryTrackResults.length === 0)
                  || (root.controller.libraryMode === "tracks"
                    && root.controller.libraryTrackQuery.trim() === ""
                    && root.controller.tracksLoaded && root.controller.libraryTracks.length === 0)
                  || (root.controller.libraryMode === "albums" && root.controller.albums.length === 0)
                  || (root.controller.libraryMode === "artists" && root.controller.artists.length === 0)
                  || (root.controller.libraryMode === "genres" && root.controller.genres.length === 0))
              centerContent: true
              iconName: "music"
              text: "No music found yet. Update the database in Settings."
            }

            EmptyState {
              anchors.fill: parent
              visible: root.controller && root.controller.connected
                && ((root.controller.libraryMode === "albums"
                    && root.controller.albums.length > 0 && root.controller.filteredAlbums.length === 0)
                  || (root.controller.libraryMode === "artists"
                    && root.controller.artists.length > 0 && root.controller.filteredArtists.length === 0)
                  || (root.controller.libraryMode === "genres"
                    && root.controller.genres.length > 0 && root.controller.filteredGenres.length === 0))
              centerContent: true
              iconName: "search"
              text: "No matches"
            }

            BusySpinner {
              anchors.centerIn: parent
              visible: root.controller && root.controller.libraryMode === "tracks"
                && ((root.controller.tracksLoading && root.controller.libraryTracks.length === 0
                    && root.controller.libraryTrackQuery.trim() === "")
                  || (root.controller.libraryTrackSearching
                    && root.controller.libraryTrackResults.length === 0))
              running: visible
            }
          }
        }
        }

        // ---- collection (album / artist / genre / playlist) ----
        Loader {
          id: collectionLoader

          anchors.fill: parent
          asynchronous: true
          onStatusChanged: viewHost._maybeFadeIn()
          active: root.controller && root.controller.view === "collection"
          sourceComponent: collectionComponent
        }
        Component {
          id: collectionComponent

        Item {
          id: collectionView

          anchors.fill: parent
          visible: root.controller && root.controller.view === "collection"

          property string _albumArtist: ""

          readonly property bool artistMode: root.controller
            && root.controller.collectionSubtitle === "Artist"
            && root.controller.artistAlbums.length > 0

          // True while the current song belongs to this collection
          // (whatever queue it arrived from), so the header button
          // toggles playback instead of reloading the collection.
          readonly property bool isPlayingCollection: {
            const c = root.controller
            if (!c || !c.currentSong || c.collectionSongs.length === 0) return false
            const curFile = String(c.currentSong.file ?? "")
            if (curFile === "") return false
            for (let i = 0; i < c.collectionSongs.length; i++) {
              if (String(c.collectionSongs[i].file ?? "") === curFile) return true
            }
            return false
          }

          function _refreshAlbumArtist() {
            const c = root.controller
            if (!c || c.collectionSubtitle !== "Album") {
              collectionView._albumArtist = ""
              return
            }
            collectionView._albumArtist = c.cachedAlbumArtist(c.collectionTitle)
            if (collectionView._albumArtist === "")
              c.ensureAlbumArtist(c.collectionTitle)
          }

          Component.onCompleted: collectionView._refreshAlbumArtist()

          Connections {
            target: root.controller
            function onCollectionTitleChanged() { collectionView._refreshAlbumArtist() }
            function onAlbumArtistReady(album, artist) {
              if (root.controller && album === root.controller.collectionTitle)
                collectionView._albumArtist = artist
            }

          }

          WheelBoost {
            scrollTarget: collectionView.artistMode ? artistPageList : null
          }

          // Artist banner backdrop (backend-acquired artwork; empty
          // outside Artist collections or when disabled). Aspect-
          // preserving crop behind the header row, fading into the
          // page background; never affects header geometry.
          Item {
            id: artistBanner

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: collectionHeaderRow.height + collectionHeaderRow.anchors.topMargin + 48
            clip: true
            visible: opacity > 0.01
            opacity: root.controller && root.controller.artistBannerUrl !== "" ? 1 : 0

            // Top-biased cover fit: scale to cover both dimensions
            // (no gaps at any window size), then take only a fifth of
            // the vertical overflow from the top — subjects/faces
            // usually sit in the upper part of a photo, where center
            // crop would slice heads off.
            Image {
              readonly property real coverScale: implicitWidth > 0
                ? Math.max(parent.width / implicitWidth, parent.height / implicitHeight) : 0
              width: coverScale > 0 ? implicitWidth * coverScale : parent.width
              height: coverScale > 0 ? implicitHeight * coverScale : parent.height
              x: (parent.width - width) / 2
              y: -Math.max(0, height - parent.height) * 0.22
              source: root.controller ? root.controller.artistBannerUrl : ""
              asynchronous: true
              cache: true
              fillMode: Image.PreserveAspectFit
            }

            Behavior on opacity {
              enabled: MotionPolicy.enabled
              Glide { ms: Ui.normalMs }
            }
          }

          Rectangle {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            height: collectionHeaderRow.height + collectionHeaderRow.anchors.topMargin + 48
            visible: artistBanner.opacity > 0.01
            opacity: artistBanner.opacity
            gradient: Gradient {
              GradientStop { position: 0; color: Ui.tint("background_0", 0.32) }
              GradientStop { position: 0.45; color: Ui.tint("background_0", 0.45) }
              GradientStop { position: 0.75; color: Ui.tint("background_0", 0.82) }
              GradientStop { position: 1; color: Ui.solid("background_0") }
            }
          }

          IconButton {
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.margins: 24
            name: "chevron-left"
            slotSize: 32
            iconSize: 16
            flat: true
            takesFocus: false
            tipText: "Back"
            tipSide: "bottom"
            onClicked: root.controller.goBack()
          }

          Row {
            id: collectionHeaderRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: 24
            anchors.topMargin: 24 + 256 * artistBanner.opacity
            spacing: 20

            Rectangle {
              width: 168
              height: 168
              radius: RoundingPolicy.radius
              color: Ui.solid("background_2")
              clip: true

              ArtImage {
                id: collectionArt
                adapter: root.controller
                radius: RoundingPolicy.radius

                anchors.fill: parent
                song: root.controller && root.controller.collectionSubtitle !== "Album"
                  && root.controller.collectionSongs.length > 0
                  ? root.controller.collectionSongs[0] : null
                album: root.controller && root.controller.collectionSubtitle === "Album"
                  ? root.controller.collectionTitle : ""
                albumArtist: collectionView._albumArtist
                edge: 384
              }
              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                  const c = root.controller
                  if (!c) return
                  if (c.collectionSubtitle === "Album") root.openAlbumLightbox(c.collectionTitle, "")
                  else if (c.collectionSongs.length > 0) root.openSongLightbox(c.collectionSongs[0])
                }
              }
            }

            Column {
              anchors.verticalCenter: parent.verticalCenter
              spacing: Ui.s
              width: parent.width - 188

              Text {
                text: (root.controller ? root.controller.collectionSubtitle : "").toUpperCase()
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                font.bold: true
              }
              Text {
                width: parent.width
                text: root.controller ? root.controller.collectionTitle : ""
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: 32
                font.bold: true
                elide: Text.ElideRight
              }
              Text {
                visible: root.controller && root.controller.collectionSubtitle === "Album"
                  && collectionView._albumArtist !== ""
                text: collectionView._albumArtist
                color: collectionAlbumArtistArea.containsMouse ? Ui.solid("accent")
                  : Ui.tint("foreground_1", 0.65)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                font.underline: collectionAlbumArtistArea.containsMouse
                elide: Text.ElideRight
                maximumLineCount: 1

                MouseArea {
                  id: collectionAlbumArtistArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: parent.text !== "" ? Qt.PointingHandCursor : Qt.ArrowCursor
                  onClicked: if (parent.text !== "")
                    root.controller.openArtist(collectionView._albumArtist)
                }
              }
              Text {
                text: {
                  const c = root.controller
                  if (!c) return ""
                  const total = c.collectionTotal >= 0 ? c.collectionTotal
                    : c.collectionSongs.length
                  const complete = c.collectionTotal < 0
                    || c.collectionSongs.length >= c.collectionTotal
                  return total + " tracks" + (complete
                    ? " - " + root.fmtDuration(root.collectionTotalSec(c.collectionSongs))
                    : "")
                }
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
              }

              Row {
                spacing: Ui.m
                topPadding: Ui.s

                IconButton {
                  anchors.bottom: parent.bottom
                  name: collectionView.isPlayingCollection
                    && root.controller && root.controller.isPlaying ? "pause" : "play"
                  slotSize: 48
                  iconSize: 22
                  flat: true
                  color: Ui.solid("accent")
                  colorKey: "background_0"
                  tipText: collectionView.isPlayingCollection
                    && root.controller && root.controller.isPlaying ? "Pause" : "Play"
                  tipSide: "bottom"
                  takesFocus: false
                  enabled: root.controller && root.controller.collectionSongs.length > 0
                  onClicked: {
                    if (collectionView.isPlayingCollection) root.controller.togglePlay()
                    else root.controller.playCollection()
                  }
                }
                Button {
                  anchors.bottom: parent.bottom
                  width: implicitWidth
                  label: "Add to queue"
                  icon: "plus"
                  variant: "outline"
                  onClicked: root.controller.addCollectionToQueue()
                }
                Button {
                  anchors.bottom: parent.bottom
                  width: implicitWidth
                  label: "Play playlist"
                  variant: "outline"
                  visible: root.controller && root.controller.collectionSubtitle === "Playlist"
                  onClicked: root.controller.loadStoredPlaylist(root.controller.collectionTitle, "play")
                }
                Button {
                  anchors.bottom: parent.bottom
                  width: implicitWidth
                  label: "Append to queue"
                  variant: "outline"
                  visible: root.controller && root.controller.collectionSubtitle === "Playlist"
                  onClicked: root.controller.loadStoredPlaylist(root.controller.collectionTitle, "append")
                }
              }
            }
          }

          DetailsHeader {
            id: collectionHeader

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: collectionHeaderRow.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.topMargin: Ui.l
            adapter: root.controller
            tracks: root.controller ? root.controller.collectionSongs : []
            sortColumn: root.controller ? root.controller.sortKey : ""
            sortDescending: root.controller ? !root.controller.sortAsc : false
            visible: !collectionView.artistMode
            onSortRequested: function(column) {
              if (root.controller)
                root.controller.setSort(column === "index" ? "pos" : column)
            }
          }

          Item {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.bottomMargin: 24
            anchors.top: collectionHeader.bottom
            anchors.topMargin: Ui.s
            visible: !collectionView.artistMode

            WheelBoost { scrollTarget: collectionList }

            ListView {
              id: collectionList
              interactive: false
              Component.onCompleted: root._restoreScrollById(collectionList, "collectionList")
              onContentYChanged: root._saveScrollById(collectionList, "collectionList")

              anchors.fill: parent
              anchors.rightMargin: collectionScrollBar.insetNeeded
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 600
              model: root.controller ? root.controller.collectionModel : []
              footer: Item {
                width: parent ? parent.width : 0
                height: collectionMoreButton.visible ? 48 : 0

                Button {
                  id: collectionMoreButton

                  anchors.centerIn: parent
                  width: implicitWidth
                  label: "Load more"
                  visible: root.controller && !root.controller.collectionLoading
                    && root.controller.collectionHasMore
                  onClicked: root.controller.loadMoreCollection()
                }
              }

              delegate: TrackRow {
                width: parent ? parent.width : 0
                adapter: root.controller
                detailsMode: true
                siblings: root.controller ? root.controller.collectionSongs : []
                showAddToQueueButton: true
                showMoreButton: true
                onMenuRequested: (item, anchor, x, y) =>
                  root.openTrackMenu(item?.song ?? item, "collection", anchor, x, y)
                onAddToQueueRequested: track =>
                  root.controller.addToQueue(track?.song ?? track)
              }
            }

            ScrollBar {
              id: collectionScrollBar

              flickable: collectionList
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: parent.top
              anchors.topMargin: 8
              anchors.bottom: parent.bottom
              anchors.bottomMargin: 8
              thickness: 3
            }

            EmptyState {
              anchors.fill: parent
              visible: root.controller && !root.controller.collectionLoading
                && root.controller.collectionSongs.length === 0
              centerContent: true
              iconName: "music-track"
              text: "No tracks here"
            }

            BusySpinner {
              anchors.centerIn: parent
              visible: root.controller && root.controller.collectionLoading
              running: visible
            }
          }

          // Artist pages: one ListView whose header carries the albums grid
          // and section titles, so the whole page is a single scroll surface
          // while track rows stay virtualized.
          ListView {
            id: artistPageList

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.bottomMargin: 24
            anchors.top: collectionHeaderRow.bottom
            anchors.topMargin: Ui.l
            visible: collectionView.artistMode
            interactive: false
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            cacheBuffer: 600
            model: collectionView.artistMode && root.controller
              ? root.controller.collectionModel : []

            header: Column {
              width: ListView.view ? ListView.view.width : 0
              spacing: Ui.l
              bottomPadding: Ui.s

              SectionHeading {
                title: "Albums"
                titleSize: 20
              }

              GridView {
                width: parent.width
                height: Math.ceil(count / Math.max(1, Math.floor(width / cellWidth))) * cellHeight
                interactive: false
                boundsBehavior: Flickable.StopAtBounds
                cellWidth: 176
                cellHeight: 216
                model: root.controller ? root.controller.artistAlbumEntries : []

                delegate: MediaCard {
                  adapter: root.controller
                  cardWidth: 160
                  preferYearSubtitle: true
                  showPlayButton: true
                }
              }

              SectionHeading {
                title: "Tracks"
                titleSize: 20
              }

              DetailsHeader {
                width: parent.width
                adapter: root.controller
                tracks: root.controller ? root.controller.collectionSongs : []
                sortColumn: root.controller ? root.controller.sortKey : ""
                sortDescending: root.controller ? !root.controller.sortAsc : false
                onSortRequested: function(column) {
                  if (root.controller)
                    root.controller.setSort(column === "index" ? "pos" : column)
                }
              }
            }

            delegate: TrackRow {
              width: ListView.view ? ListView.view.width : 0
              adapter: root.controller
              detailsMode: true
              siblings: root.controller ? root.controller.collectionSongs : []
              showAddToQueueButton: true
              showMoreButton: true
              onMenuRequested: (item, anchor, x, y) =>
                root.openTrackMenu(item?.song ?? item, "collection", anchor, x, y)
              onAddToQueueRequested: track =>
                root.controller.addToQueue(track?.song ?? track)
            }
          }

          ScrollBar {
            id: artistPageScrollBar

            flickable: artistPageList
            anchors.right: parent.right
            anchors.rightMargin: 1
            anchors.top: artistPageList.top
            anchors.topMargin: 8
            anchors.bottom: artistPageList.bottom
            anchors.bottomMargin: 8
            thickness: 3
            visible: collectionView.artistMode
          }
        }
        }

        // ---- folders (lsinfo browser) ----
        Loader {
          id: foldersLoader

          anchors.fill: parent
          asynchronous: true
          onStatusChanged: viewHost._maybeFadeIn()
          active: root.controller && root.controller.view === "folders"
          sourceComponent: foldersComponent
        }
        Component {
          id: foldersComponent

        Item {
          anchors.fill: parent
          visible: root.controller && root.controller.view === "folders"

          Row {
            id: folderHeaderRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: 24
            spacing: Ui.m

            IconButton {
              anchors.verticalCenter: parent.verticalCenter
              name: "arrow"
              slotSize: 32
              iconSize: 16
              flat: true
              takesFocus: false
              tipText: "Up"
              tipSide: "bottom"
              enabled: root.controller && root.controller.folderPath !== ""
              onClicked: root.controller.goFolderParent()
            }
            Text {
              anchors.verticalCenter: parent.verticalCenter
              width: Math.max(0, parent.width - 44)
              text: !root.controller ? ""
                : (root.controller.folderPath === "" ? "All music" : root.controller.folderPath)
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontL
              font.bold: true
              elide: Text.ElideRight
              maximumLineCount: 1
            }
          }

          Item {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.bottomMargin: 24
            anchors.top: folderHeaderRow.bottom
            anchors.topMargin: Ui.s

            WheelBoost { scrollTarget: folderList }

            ListView {
              id: folderList
              interactive: false
              Component.onCompleted: contentY = root._savedScrollY["folderList"] ?? 0
              onContentYChanged: root._savedScrollY["folderList"] = contentY

              anchors.fill: parent
              anchors.rightMargin: folderScrollBar.insetNeeded
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 600
              model: root.controller ? root.controller.folderEntries : []

              delegate: Item {
                id: folderRow

                required property var modelData
                required property int index

                readonly property string kind: String(modelData.kind ?? "file")
                readonly property bool hovered: folderNavArea.containsMouse

                width: parent ? parent.width : 0
                height: kind === "file" ? 52 : 44

                Rectangle {
                  anchors.fill: parent
                  visible: folderRow.kind !== "file"
                  color: folderRow.hovered ? Ui.tint("foreground_1", 0.07)
                    : (folderRow.index % 2 === 0 ? Ui.tint("foreground_1", 0.045) : "transparent")
                }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Ui.m
                  anchors.rightMargin: Ui.xl
                  spacing: Ui.m
                  visible: folderRow.kind !== "file"

                  Icon {
                    anchors.verticalCenter: parent.verticalCenter
                    name: folderRow.kind === "directory" ? "file-folder" : "list"
                    size: 18
                    colorKey: "foreground_1"
                  }
                  Text {
                    anchors.verticalCenter: parent.verticalCenter
                    width: Math.max(0, parent.width - 36 - 2 * Ui.m)
                    text: String(folderRow.modelData.name ?? "")
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontM
                    elide: Text.ElideRight
                    maximumLineCount: 1
                  }
                  Icon {
                    anchors.verticalCenter: parent.verticalCenter
                    name: "chevron-right"
                    size: 16
                    colorKey: "foreground_1"
                    opacity: 0.55
                  }
                }
                MouseArea {
                  id: folderNavArea

                  anchors.fill: parent
                  hoverEnabled: true
                  enabled: folderRow.kind !== "file"
                  cursorShape: Qt.PointingHandCursor
                  onClicked: {
                    if (!root.controller) return
                    if (folderRow.kind === "directory")
                      root.controller.openFolder(String(folderRow.modelData.directory ?? ""))
                    else
                      root.controller.openStoredPlaylist(String(folderRow.modelData.playlist ?? ""))
                  }
                }

                TrackRow {
                  anchors.fill: parent
                  visible: folderRow.kind === "file"
                  modelData: folderRow.modelData
                  index: folderRow.index
                  adapter: root.controller
                  singleClickActivates: false
                  doubleClickActivates: true
                  hoverPlayButton: true
                  showAddToQueueButton: true
                  showMoreButton: true
                  onMenuRequested: (item, anchor, x, y) =>
                    root.openTrackMenu(item?.song ?? item, "folders", anchor, x, y)
                  onAddToQueueRequested: track =>
                    root.controller.addToQueue(track?.song ?? track)
                }
              }
            }

            ScrollBar {
              id: folderScrollBar

              flickable: folderList
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: parent.top
              anchors.topMargin: 8
              anchors.bottom: parent.bottom
              anchors.bottomMargin: 8
              thickness: 3
            }

            EmptyState {
              anchors.fill: parent
              centerContent: true
              visible: root.controller && root.controller.folderLoaded
                && root.controller.folderEntries.length === 0
              iconName: "file-folders"
              text: "This folder is empty"
            }

            BusySpinner {
              anchors.centerIn: parent
              visible: root.controller && root.controller.folderLoading
              running: visible
            }
          }
        }
        }

        // ---- playlists (stored playlists, own tab) ----
        Loader {
          id: playlistsLoader

          anchors.fill: parent
          asynchronous: true
          onStatusChanged: viewHost._maybeFadeIn()
          active: root.controller && root.controller.view === "playlists"
          sourceComponent: playlistsComponent
        }
        Component {
          id: playlistsComponent

        Item {
          anchors.fill: parent
          visible: root.controller && root.controller.view === "playlists"

          Row {
            id: playlistsHeaderRow

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: 24
            spacing: Ui.m

            Text {
              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - 44
              text: "Playlists"
              color: Ui.solid("foreground_0")
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontL
              font.bold: true
              elide: Text.ElideRight
              maximumLineCount: 1
            }
            IconButton {
              anchors.verticalCenter: parent.verticalCenter
              name: "update"
              slotSize: 32
              iconSize: 15
              flat: true
              takesFocus: false
              tipText: "Refresh playlists"
              tipSide: "bottom"
              onClicked: root.controller.loadPlaylists()
            }
          }

          Item {
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.leftMargin: 24
            anchors.rightMargin: 24
            anchors.bottomMargin: 24
            anchors.top: playlistsHeaderRow.bottom
            anchors.topMargin: Ui.s

            WheelBoost { scrollTarget: playlistsList }

            ListView {
              id: playlistsList
              interactive: false
              Component.onCompleted: contentY = root._savedScrollY["playlistsList"] ?? 0
              onContentYChanged: root._savedScrollY["playlistsList"] = contentY

              anchors.fill: parent
              anchors.rightMargin: playlistsScrollBar.insetNeeded
              clip: true
              boundsBehavior: Flickable.StopAtBounds
              cacheBuffer: 400
              model: root.controller ? root.controller.playlists : []

              delegate: Item {
                id: playlistRow

                required property var modelData
                required property int index

                readonly property bool hovered: playlistRowArea.containsMouse

                width: parent ? parent.width : 0
                height: 44

                Rectangle {
                  anchors.fill: parent
                  color: playlistRow.hovered ? Ui.tint("foreground_1", 0.07)
                    : (playlistRow.index % 2 === 0 ? Ui.tint("foreground_1", 0.045) : "transparent")
                }
                Row {
                  anchors.fill: parent
                  anchors.leftMargin: Ui.m
                  anchors.rightMargin: Ui.xl
                  spacing: Ui.m

                  Icon {
                    anchors.verticalCenter: parent.verticalCenter
                    name: "list"
                    size: 18
                    colorKey: "foreground_1"
                  }
                  Text {
                    anchors.verticalCenter: parent.verticalCenter
                    width: Math.max(0, parent.width - 36 - 2 * Ui.m)
                    text: String(playlistRow.modelData.name ?? "")
                    color: Ui.solid("foreground_0")
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontM
                    elide: Text.ElideRight
                    maximumLineCount: 1
                  }
                  Icon {
                    anchors.verticalCenter: parent.verticalCenter
                    name: "chevron-right"
                    size: 16
                    colorKey: "foreground_1"
                    opacity: 0.55
                  }
                }
                MouseArea {
                  id: playlistRowArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.controller.openStoredPlaylist(String(playlistRow.modelData.name ?? ""))
                }
              }
            }

            ScrollBar {
              id: playlistsScrollBar

              flickable: playlistsList
              anchors.right: parent.right
              anchors.rightMargin: 1
              anchors.top: parent.top
              anchors.topMargin: 8
              anchors.bottom: parent.bottom
              anchors.bottomMargin: 8
              thickness: 3
            }

            EmptyState {
              anchors.fill: parent
              visible: root.controller && root.controller.playlistsLoaded
                && root.controller.playlists.length === 0
              centerContent: true
              iconName: "list"
              text: "No playlists yet"
            }

            BusySpinner {
              anchors.centerIn: parent
              visible: root.controller && !root.controller.playlistsLoaded
              running: visible
            }
          }
        }
        }

        // ---- settings (demand-loaded: the graph stays out of cold boot) ----
        Loader {
          id: settingsLoader

          anchors.fill: parent
          active: root.controller && root.controller.view === "settings"
          asynchronous: true
          onStatusChanged: viewHost._maybeFadeIn()
          sourceComponent: settingsComponent
        }

        Component {
          id: settingsComponent

          MpdPlayerSettings {
            controller: root.controller
          }
        }
      }

      // ---- lyrics overlay ----
      // Full-bleed shared lyrics panel as an overlay over the page
      // (the YT Music shape): the page stays loaded underneath,
      // the panel slides in/out over it and unpresents on slide
      // completion. Solid ground edge to edge, no backdrop art or
      // header chrome, pane scale derived from height. Close via
      // the playback bar's lyrics button, Escape, or Ctrl+L.
      LyricsPanel {
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.top: banner.bottom
        z: 3
        adapter: root.controller
        embedded: true
      }
    }

    // ---------- rail (plain, AudioSettings pattern; overlays the body) ----------
    SoftShadow {
      host: rail
      blur: 14
      color: "#33000000"
    }

    Rectangle {
      id: rail

      enabled: root._artK <= 0.01
      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: playerBar.top
      width: railHover.hovered && !(root.controller && root.controller.settings.sidebarLocked === true)
        ? root.railOpenW : root.railW
      color: Ui.solid("background_1")
      clip: true

      Behavior on width {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }

      readonly property real openness: Math.max(0, Math.min(1,
        (rail.width - root.railW) / (root.railOpenW - root.railW)))
      readonly property int selectedIndex: {
        const c = root.controller
        if (!c) return -1
        if (c.view === "home") return 0
        if (c.view === "search") return 1
        if (c.view === "library") {
          if (c.libraryMode === "tracks") return 2
          if (c.libraryMode === "albums") return 3
          if (c.libraryMode === "artists") return 4
          if (c.libraryMode === "genres") return 5
        }
        if (c.view === "folders") return 6
        if (c.view === "playlists") return 7
        return -1
      }

      HoverHandler {
        id: railHover
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
      }

      Rectangle {
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: Ui.tint("foreground_1", 0.08)
      }

      // Travelling selection surface: one glider for the whole rail.
      Item {
        id: navSelection

        x: Ui.s / 2
        y: Ui.m + Math.max(0, rail.selectedIndex) * (36 + Ui.s / 2)
        width: Math.max(0, rail.width - Ui.s)
        height: 36
        visible: rail.selectedIndex >= 0

        Behavior on y {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
        }

        Rectangle {
          anchors.fill: parent
          radius: RoundingPolicy.radius
          color: Ui.tint("accent", 0.12)
        }
        Rectangle {
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
          width: 2
          height: 16
          radius: 1
          color: Ui.solid("accent")
        }
      }

      Column {
        id: railNav

        anchors.left: parent.left
        anchors.top: parent.top
        anchors.topMargin: Ui.m
        width: rail.width
        spacing: Ui.s / 2

        Repeater {
          model: [
            { key: "home", icon: "home", label: "Home" },
            { key: "search", icon: "search", label: "Search" },
            { key: "tracks", icon: "music-track", label: "Tracks" },
            { key: "albums", icon: "music-album", label: "Albums" },
            { key: "artists", icon: "music-artist", label: "Artists" },
            { key: "genres", icon: "grid", label: "Genres" },
            { key: "folders", icon: "file-folders", label: "Folders" },
            { key: "playlists", icon: "list", label: "Playlists" }
          ]

          delegate: Item {
            id: navRow

            required property var modelData
            required property int index

            readonly property bool selected: rail.selectedIndex === navRow.index
            readonly property bool hovered: navHover.hovered
            readonly property int iconX: Math.round((root.railW - 18) / 2)
            readonly property int labelX: navRow.iconX + 18 + Ui.m

            width: railNav.width
            height: 36

            Rectangle {
              anchors.fill: parent
              anchors.leftMargin: Ui.s / 2
              anchors.rightMargin: Ui.s / 2
              radius: RoundingPolicy.radius
              color: navRow.hovered && !navRow.selected
                ? Ui.tint("foreground_1", 0.06) : "transparent"
            }

            Icon {
              x: navRow.iconX
              anchors.verticalCenter: parent.verticalCenter
              name: navRow.modelData.icon
              size: 18
              colorKey: navRow.selected ? "accent" : "foreground_1"
            }

            Text {
              x: navRow.labelX
              anchors.verticalCenter: parent.verticalCenter
              width: Math.max(0, root.railOpenW - x - Ui.m)
              text: navRow.modelData.label
              color: navRow.selected ? Ui.solid("foreground_0") : Ui.tint("foreground_1", 0.8)
              font.family: Ui.fontFamily
              font.pixelSize: Ui.fontM
              font.bold: navRow.selected
              elide: Text.ElideRight
              maximumLineCount: 1
              opacity: rail.openness
            }

            HoverHandler { id: navHover }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.activateNav(navRow.modelData.key)
            }
          }
        }
      }


      // Settings row above the lock; paints its own selected state (the
      // nav glider stays hidden in the settings view).
      Item {
        id: railSettingsRow

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: railLock.top
        anchors.bottomMargin: Ui.s
        height: 36

        readonly property bool selected: root.controller
          && root.controller.view === "settings"
        readonly property int iconX: Math.round((root.railW - 18) / 2)

        Rectangle {
          anchors.fill: parent
          anchors.leftMargin: Ui.s / 2
          anchors.rightMargin: Ui.s / 2
          radius: RoundingPolicy.radius
          color: railSettingsRow.selected ? Ui.tint("accent", 0.12)
            : (settingsHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent")
        }

        Icon {
          x: railSettingsRow.iconX
          anchors.verticalCenter: parent.verticalCenter
          name: "settings"
          size: 18
          colorKey: railSettingsRow.selected ? "accent" : "foreground_1"
        }

        Text {
          x: railSettingsRow.iconX + 18 + Ui.m
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(0, root.railOpenW - x - Ui.m)
          text: "Settings"
          color: railSettingsRow.selected ? Ui.solid("foreground_0")
            : Ui.tint("foreground_1", 0.8)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: railSettingsRow.selected
          elide: Text.ElideRight
          maximumLineCount: 1
          opacity: rail.openness
        }

        HoverHandler {
          id: settingsHover
          cursorShape: Qt.PointingHandCursor
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: if (root.controller) root.controller.setView("settings")
        }
      }

      // The lock: on = locked shut (icons only, hover does not open).
      Item {
        id: railLock

        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        anchors.bottomMargin: Ui.m
        height: 36

        readonly property bool locked: root.controller
          && root.controller.settings.sidebarLocked === true
        readonly property int iconX: Math.round((root.railW - 18) / 2)

        Rectangle {
          anchors.fill: parent
          anchors.leftMargin: Ui.s / 2
          anchors.rightMargin: Ui.s / 2
          radius: RoundingPolicy.radius
          color: lockHover.hovered ? Ui.tint("foreground_1", 0.06) : "transparent"
        }

        Icon {
          x: railLock.iconX
          anchors.verticalCenter: parent.verticalCenter
          name: railLock.locked ? "lock" : "lock-keyhole-open"
          size: 18
          colorKey: railLock.locked ? "accent" : "foreground_1"
        }

        Text {
          x: railLock.iconX + 18 + Ui.m
          anchors.verticalCenter: parent.verticalCenter
          width: Math.max(0, root.railOpenW - x - Ui.m)
          text: railLock.locked ? "Locked" : "Unlocked"
          color: Ui.tint("foreground_1", 0.75)
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          elide: Text.ElideRight
          maximumLineCount: 1
          opacity: rail.openness
        }

        HoverHandler {
          id: lockHover
          cursorShape: Qt.PointingHandCursor
        }

        ToolTip {
          anchorItem: railLock
          text: railLock.locked ? "Sidebar locked; click to unlock" : ""
          open: railLock.locked && lockHover.hovered
          side: "right"
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: root.controller.setSetting("sidebarLocked", !railLock.locked)
        }
      }
    }

    // ---------- right panel (queue) ----------
    Rectangle {
      id: rightPanel

      enabled: root._artK <= 0.01
      anchors.top: parent.top
      anchors.right: parent.right
      anchors.bottom: playerBar.top
      width: root.panelShown
        ? (root._panelDragWidth > 0 ? root._panelDragWidth : root.panelWidth)
        : (peekOpen ? 84 : 28)
      color: Ui.solid("background_1")
      clip: true

      // Hover hint: the closed peeking strip slides out a little while
      // hovered, its content faded, without changing the persisted
      // toggle. Clicking the strip pins the panel open. Both hover
      // sources count: the strip's own handler (its MouseArea claims
      // hover exclusively over the closed strip) and this panel's.
      readonly property bool peekOpen: (panelHover.hovered || peekHover.hovered)
        && !root.panelForcedHidden

      HoverHandler { id: panelHover }

      onPeekOpenChanged: {
        if (!root.panelShown && root.controller)
          root.controller.noteQueueVisible(peekOpen)
      }

      Behavior on width {
        enabled: MotionPolicy.enabled && !root._panelResizing
        NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
      }

      Rectangle {
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 1
        color: panelResizeArea.containsMouse || panelResizeArea.pressed
          ? Ui.tint("accent", 0.45) : Ui.tint("foreground_1", 0.13)

        Behavior on color {
          enabled: MotionPolicy.enabled
          ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }

      // Shared queue panel (qs.common.music): the YT Music queue
      // surface — hide strip, count title, Clear, reorderable rows,
      // Load more, empty state. The player bar already shows the
      // current track, so no now-playing card lives here any more.
      // Resize, peek and forced-hidden stay with this host (below
      // and in panelPeek): panelShown / _panelDragWidth /
      // noteQueueVisible are MPD's and unchanged.
      QueuePanel {
        id: queuePanel

        anchors.fill: parent
        adapter: root.controller
        panelOpened: root.panelShown
        visible: rightPanel.width > 48
        opacity: root.panelShown ? 1
          : (rightPanel.peekOpen || rightPanel.width > 48 ? 0.35 : 1)
        enabled: root.panelShown

        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs }
        }
      }

      // The one queue-scroll writer on track change: keep the
      // current row visible, gliding it to centre in Random mode.
      // The glide rides the panel's own WheelBoost animation, so a
      // wheel boost can never fight it over contentY.
      Connections {
        target: root.controller
        ignoreUnknownSignals: true

        function onCurrentSongChanged() {
          const c = root.controller
          if (!c || !c.currentEntryId) return
          const entries = c.queueEntries ?? []
          let idx = -1
          for (let i = 0; i < entries.length; i++) {
            if (String(entries[i].entryId ?? "") === String(c.currentEntryId)) {
              idx = i
              break
            }
          }
          if (idx < 0) return
          const list = queuePanel.listItem
          if (list === null || list === undefined) return
          if (c.status && c.status.random === true) {
            queuePanel.wheelBoostItem?.glideTo(list,
              idx * 52 - (list.height - 52) / 2,
              MotionPolicy.duration(Ui.normalMs))
          } else {
            list.positionViewAtIndex(idx, ListView.Contain)
          }
        }
      }
    }

    // Panel resizer: a 10px handle inside the panel's left edge, the
    // FileManager sidepanel pattern. Dragging updates the live width;
    // the persisted width commits on release.
    Rectangle {
      id: panelResizer

      x: rightPanel.x
      width: 10
      anchors.top: parent.top
      anchors.bottom: playerBar.top
      z: 20
      visible: root.panelShown
      color: "transparent"

      MouseArea {
        id: panelResizeArea

        anchors.fill: parent
        enabled: root._artK <= 0.01
        hoverEnabled: true
        acceptedButtons: Qt.LeftButton
        preventStealing: true
        cursorShape: Qt.SplitHCursor
        onPressed: mouse => {
          root._panelResizing = true
          root._panelResizeStartX = mapToItem(content, mouse.x, 0).x
          root._panelResizeStartWidth = rightPanel.width
        }
        onPositionChanged: mouse => {
          if (!pressed) return
          root._resizePanel(mapToItem(content, mouse.x, 0).x)
        }
        onReleased: {
          root._panelResizing = false
          root._commitPanelWidth()
        }
        onCanceled: {
          root._panelResizing = false
          root._commitPanelWidth()
        }
      }
    }

    // Peeking strip: when the panel is closed (or forced hidden by a
    // narrow window) a slim edge strip with a chevron stays visible;
    // clicking anywhere on the strip — including the faded content
    // revealed as it slides out on hover — opens the panel. The strip
    // therefore spans the panel's live width; the chevron stays centred
    // on the always-visible 28px edge slice.
    Item {
      id: panelPeek

      x: rightPanel.x
      width: rightPanel.width
      anchors.top: parent.top
      anchors.bottom: playerBar.top
      visible: !root.panelShown && root._artK <= 0.01

      Item {
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        width: 28

        Icon {
          anchors.centerIn: parent
          name: "chevron-left"
          size: 17
          colorKey: !root.panelForcedHidden && peekHover.hovered
            ? "accent" : "foreground_1"
          opacity: root.panelForcedHidden ? Ui.disabledOpacity : 1
        }
      }

      HoverHandler { id: peekHover }

      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        enabled: !root.panelForcedHidden && root._artK <= 0.01
        cursorShape: enabled ? Qt.PointingHandCursor : Qt.ForbiddenCursor
        onClicked: root.controller.setSetting("showRightPanel", true)
      }

      ToolTip {
        anchorItem: panelPeek
        text: "Panel hidden: window too narrow"
        open: root.panelForcedHidden && peekHover.hovered
        side: "left"
      }
    }

    // ---------- player bar ----------
    // Shared playback bar (qs.common.music): current artwork/title,
    // transport, seek and volume over this controller's adapter
    // surface. Artwork clicks land on the window lightbox below.
    PlaybackBar {
      id: playerBar

      enabled: root._artK <= 0.01
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      adapter: root.controller
      onArtworkClicked: root.openSongLightbox(root.controller?.currentSong ?? null)
    }

    // ---------- context menu ----------
    // Outside-click net (the Paint pattern): the shared menu has no
    // dismissal of its own, the host catches clicks outside the card.
    MouseArea {
      anchors.fill: parent
      visible: trackMenu.open
      z: 269
      acceptedButtons: Qt.AllButtons
      onClicked: {
        trackMenu.close()
        content.forceActiveFocus()
      }
      onWheel: wheel => { wheel.accepted = true }
    }

    ContextMenu {
      id: trackMenu

      autoClose: true
      placement: "point"
      boundWidth: content.width
      boundHeight: content.height
      edge: 8
      z: 270
      onActivated: entry => {
        const payload = entry.payload ?? ({})
        root.runTrackAction(String(payload.action ?? ""), payload.song ?? null,
          String(payload.value ?? ""))
      }
    }

    // ---------- toast ----------
    Card {
      id: toastCard

      visible: opacity > 0.001
      opacity: root.controller && root.controller.toastActive ? 1 : 0
      x: content.width - width - Ui.l
      y: content.height - playerBar.height - height - Ui.m
      width: Math.min(content.width - 32, toastText.implicitWidth + 2 * Ui.outerPad)
      height: toastText.implicitHeight + 2 * Ui.outerPad
      captureInput: false
      z: 260

      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
      transform: Translate { y: 8 * (1 - toastCard.opacity) }

      Text {
        id: toastText

        anchors.centerIn: parent.contentArea
        text: root.controller ? root.controller.toast : ""
        color: Ui.solid("foreground_0")
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
        width: Math.min(implicitWidth, content.width - 56)
      }
    }

    // ---------- artwork lightbox ----------
    Item {
      id: lightbox

      anchors.fill: parent
      visible: root._artK > 0.01
      z: 500

      Rectangle {
        anchors.fill: parent
        color: Ui.tint("background_0", 0.82)
        opacity: root._artK
      }

      Image {
        id: lightboxImage

        anchors.centerIn: parent
        width: Math.min(parent.width - 96, 880)
        height: Math.min(parent.height - 96, 880)
        fillMode: Image.PreserveAspectFit
        asynchronous: true
        cache: true
        opacity: root._artK
        source: root.expandedArtUrl
        transform: Scale {
          origin.x: lightboxImage.width / 2
          origin.y: lightboxImage.height / 2
          xScale: 0.92 + 0.08 * root._artK
          yScale: 0.92 + 0.08 * root._artK
        }
      }

      MouseArea {
        anchors.fill: parent
        hoverEnabled: true
        onClicked: root.closeLightbox()
      }

      IconButton {
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: Ui.l
        name: "xmark"
        slotSize: 36
        iconSize: 18
        flat: true
        takesFocus: false
        tipText: "Close"
        tipSide: "bottom"
        opacity: root._artK
        onClicked: root.closeLightbox()
      }
    }

    Connections {
      target: root.controller
      function onArtworkReady(key, url) {
        if (url !== "" && key === root._pendingLightboxKey) {
          root._pendingLightboxKey = ""
          root.openLightbox(url)
          if (root.controller) root.controller.releaseArtworkDemand(key)
        }
      }
    }
  }

  // Effective panel visibility: the user's toggle, but never at widths
  // where panel + rail + content cannot breathe.
  readonly property bool panelShown: controller
    && controller.settings.showRightPanel === true
    && content.width > 1120

  // Panel width: persisted intent, clamped for the smallest shown window.
  readonly property int panelWidth: {
    const w = controller ? Number(controller.settings.rightPanelWidth) || 320 : 320
    return Math.max(260, Math.min(560, w))
  }
  property real _panelDragWidth: -1
  property bool _panelResizing: false
  property real _panelResizeStartX: 0
  property real _panelResizeStartWidth: 0

  function _resizePanel(sceneX) {
    const maxW = Math.max(260, Math.min(560, content.width - railW - 400))
    root._panelDragWidth = Math.max(260,
      Math.min(maxW, root._panelResizeStartWidth - (sceneX - root._panelResizeStartX)))
  }

  function _commitPanelWidth() {
    if (controller && root._panelDragWidth > 0)
      controller.setSetting("rightPanelWidth", Math.round(root._panelDragWidth))
    root._panelDragWidth = -1
  }

  readonly property bool panelForcedHidden: controller
    && controller.settings.showRightPanel === true && content.width <= 1120

  function _syncPanelForced() {
    if (controller) controller.setPanelForcedHidden(panelForcedHidden)
  }

  Component.onCompleted: {
    root._syncPanelForced()
    // Attached after the surface may already be mapped and active: take
    // keyboard focus explicitly instead of relying on the initial focus pass.
    Qt.callLater(() => content.forceActiveFocus())
  }

  property Connections panelSync: Connections {
    target: root.controller
    function onSettingsChanged() { root._syncPanelForced() }
  }

  onPanelShownChanged: {
    if (!controller) return
    controller.noteQueueVisible(panelShown)
    root._syncPanelForced()
  }

  function activateNav(key) {
    const c = controller
    if (!c) return
    if (key === "home") c.setView("home")
    else if (key === "search") c.setView("search")
    else if (key === "folders") c.setView("folders")
    else if (key === "playlists") c.setView("playlists")
    else {
      c.setLibraryMode(key)
      c.setView("library")
    }
  }

  function libraryPlaceholder(mode) {
    if (mode === "albums") return "Filter albums..."
    if (mode === "artists") return "Filter artists..."
    if (mode === "genres") return "Filter genres..."
    return "Search tracks..."
  }

  function libraryQuery(mode) {
    const c = controller
    if (!c) return ""
    if (mode === "albums") return c.libraryAlbumQuery
    if (mode === "artists") return c.libraryArtistQuery
    if (mode === "genres") return c.libraryGenreQuery
    return c.libraryTrackQuery
  }

  function setLibraryQuery(text) {
    if (controller) controller.setScopedLibraryQuery(text)
  }

  function libraryMoreVisible() {
    const c = controller
    if (!c || c.libraryMode !== "tracks") return false
    if (c.libraryTrackQuery.trim() !== "")
      return c.libraryTrackSearchDone && !c.libraryTrackSearching
        && c.libraryTrackSearchHasMore
    return c.tracksLoaded && !c.tracksLoading && c.libraryTracksHasMore
  }

  function libraryLoadMore() {
    const c = controller
    if (!c) return
    if (c.libraryTrackQuery.trim() !== "") c.loadMoreLibraryTrackSearch()
    else c.loadMoreLibraryTracks()
  }

}
