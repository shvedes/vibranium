pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0
import "../Core/theme/DeviceIcons.js" as DeviceIcons

// The persistent playback bar: current artwork/title, transport,
// seek lane and volume. It binds only to controller state — the
// interpolated position advances on the shared PlaybackClock
// anchor while playing, and the seek lane commits on release
// through SliderRow's commit mode, never per drag move.
Rectangle {
  id: root

  property var adapter: null
  // Compatibility name for hosts written against a concrete
  // controller property; new hosts bind `adapter`.
  property alias controller: root.adapter

  // Host hooks for adapters without the matching intent: the
  // artwork enlarger (MPD lightbox) and the item menu.
  signal artworkClicked
  signal itemMenuRequested(var item, var siblings, Item anchor, real x, real y)

  readonly property var _current: root.adapter !== null
    ? (root.adapter.currentTrack ?? null) : null
  // Podcast/episode playback (the same shapes the title link
  // guards on): no lyrics surface exists for spoken shows.
  // Known-empty queue (snapshot length 0): the queue affordances
  // go unavailable while nothing is queued and the panel hidden.
  readonly property bool queueEmpty: {
    const a = root.adapter
    if (a === null || a === undefined) return false
    return Number(a.snapshot?.queueLength ?? -1) === 0
  }
  readonly property bool currentIsPodcastEpisode: {
    const t = root._current
    if (t === null || t === undefined) return false
    return String(t.itemType ?? "").toLowerCase() === "episode"
      || String(t.videoType ?? "").toLowerCase() === "episode"
      || String(t.episodeId ?? "") !== ""
      || String(t.podcastId ?? "") !== ""
      || String(t.albumId ?? "").startsWith("MPSP")
  }
  // Video playback (the same backend classification as the
  // track lists): official/user videos, or a "video" itemType.
  readonly property bool currentIsVideo: {
    const t = root._current
    if (t === null || t === undefined) return false
    const videoType = String(t.videoType ?? "")
    return videoType === "officialVideo" || videoType === "userVideo"
      || String(t.itemType ?? "") === "video"
  }
  // "Songs only" (the yt-music adapter's setting fact) suppresses
  // the video badge, as in the track lists. Adapters without the
  // fact count as off.
  readonly property bool songsOnly: root.adapter !== null
    && root.adapter !== undefined
    && root.adapter.songsOnlySetting === true
  // Volume lanes exist for adapters with a level surface: MPD Player's
  // own mixer, and YT Music's mirror of its live PipeWire stream node.
  readonly property bool volumeControl: root.adapter !== null
    && root.adapter !== undefined && root.adapter.volumeControl === true
  readonly property real _volume01: {
    const a = root.adapter
    if (a === null || a === undefined || !root.volumeControl) return 0
    const v = Number(a.volume01 !== undefined && a.volume01 !== null
      ? a.volume01 : (a.volume ?? 0)) || 0
    return Math.max(0, Math.min(1, v))
  }
  readonly property bool _volumeMuted: {
    const a = root.adapter
    return root.volumeControl && a !== null && a !== undefined
      && a.muted === true
  }
  readonly property bool canDownloadCurrent: {
    const a = root.adapter
    if (a === null || a === undefined || root._current === null) return false
    if (typeof a.canDownload === "function")
      return a.canDownload(root._current) === true
    return a.canDownload === true
  }

  function _fmt(sec) {
    const a = root.adapter
    if (a !== null && a !== undefined && typeof a.fmtTime === "function")
      return a.fmtTime(sec)
    const s = Math.max(0, Math.round(Number(sec) || 0))
    return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0")
  }

  function _call(name, args) {
    const a = root.adapter
    if (a !== null && a !== undefined && typeof a[name] === "function")
      a[name].apply(a, args)
  }

  // The lyrics pad's glyph, exposed for probes: it is the shared
  // "lyrics" icon every other player surface uses, never "text".
  readonly property string lyricsIconName: lyricsButton.name
  // The artwork click target, exposed for probes.
  readonly property var artworkBox: artBox
  readonly property bool artworkClickable: artMouse.enabled
  readonly property var artworkSettledItem: art
  readonly property var artworkTopItem: artTop
  readonly property string artworkSettledSource: root._settledArtSource
  readonly property string artworkIncomingSource: root.barArtSource
  readonly property var likeButtonItem: likeButton
  readonly property var artistLineItem: artistLine
  readonly property var artistTextItem: artistLine.legacyTextItem
  readonly property var titleTextItem: titleText
  readonly property var videoBadgeItem: barVideoBadge
  readonly property var infoColumnItem: infoColumn
  readonly property var leftGroupItem: leftGroup
  readonly property var centreGroupItem: centreGroup
  readonly property var rightGroupItem: rightGroup
  readonly property var volumeLaneItem: volumeLane
  readonly property var seekSliderItem: seekSlider
  // The artist line (shared ArtistLine) is a link only for a real,
  // identified artist; segments link independently inside it.
  readonly property bool artistClickable: artistLine.clickable
  readonly property bool artistLinkHot: artistLine.linkHot
  // The title opens the track's own page
  // (browse{kind:"track", id:<videoId>}) whenever the track carries
  // a video id. Only an id-less track falls back to the older
  // derivation: albumId by shape (MPRE album / VL playlist / UC
  // artist), else the artist.
  // Title click: the album this track belongs to — except
  // singles/EPs, which have no album to speak of and open the
  // track page instead. No album at all also lands on the track
  // page; id-less (local) tracks fall back to artist.
  readonly property var titleDestination: {
    const c = root.adapter
    if (c === null || c.currentTrack === null || c.currentTitle === "")
      return null
    const track = c.currentTrack
    const videoId = String(track.id ?? "")
    const releaseType = String(track.itemType ?? "").toLowerCase()
    // Local-library tracks (MPD) have no browse page to open; the
    // artist line below still links.
    if (track.local === true) return null
    // Episode titles are not a link (the generic track page is
    // empty for them); the show name under the title is the
    // way to the podcast page. Right-click menu still works.
    // Player tracks often carry the show only as an MPSP albumId.
    const albumId = String(track.albumId ?? "")
    if (releaseType === "episode"
        || String(track.episodeId ?? "") !== ""
        || String(track.podcastId ?? "") !== ""
        || albumId.startsWith("MPSP"))
      return null
    const artistName = String(track.artist ?? "")
    if (releaseType !== "single" && releaseType !== "ep") {
      if (albumId.startsWith("MPRE"))
        return { kind: "album", id: albumId, title: String(track.album ?? "") }
      if (albumId.startsWith("VL"))
        return { kind: "playlist", id: albumId, title: artistName }
      if (albumId.startsWith("UC"))
        return { kind: "artist", id: albumId, title: artistName }
    }
    if (videoId !== "")
      return { kind: "track", id: videoId, title: c.currentTitle }
    const artistId = String(track.artistId ?? "")
    if (artistId !== "")
      return { kind: "artist", id: artistId, title: artistName }
    return null
  }
  // Local-file playback marker: the snapshot track carries
  // `downloaded` only when the download index owns this id (the
  // resolver plays those offline-first), so this is exact.
  readonly property bool downloadActiveForCurrent: root.adapter !== null
    && root.adapter.currentTrack !== null
    && typeof root.adapter.downloadActive === "function"
    && root.adapter.downloadActive(
        String(root.adapter.currentTrack.id ?? ""))
  readonly property bool currentDownloaded: root.adapter !== null
    && root.adapter.currentTrack !== null
    && root.adapter.currentTrack.downloaded === true
  // While a load is in flight the transport button grays out; a
  // seek started from playing keeps the pause glyph (the intent
  // is still playing), a paused seek keeps the play glyph.
  readonly property bool _playBusy: root.adapter !== null
    && root.adapter.playbackBusy
  readonly property bool _playGlyphPause: root.adapter !== null
    && (root.adapter.isPlaying
      || (root._playBusy && root.adapter.wantPlay))
  readonly property bool titleClickable: root.titleDestination !== null
  readonly property bool titleLinkHot: root.titleClickable
    && titleMouse.containsMouse && !VbContext.contextMenu.hoverBlocked
  readonly property bool hasArtists: artistLine.segmented
  readonly property var artistSegmentsItem: artistLine.segmentsItem

  // Track-info column width: up to 320px where the window allows,
  // floored at 200px, always leaving the centred transport its
  // minimum lane (the centre column is anchored between the two
  // side groups, so it can never be overlapped — at the 1080px
  // window minimum this yields the full 320px info column and a
  // 320px centre).
  readonly property int infoColumnWidth: Math.max(200,
    Math.min(320, root.width - 572))

  // Artwork crossfade on track switch: the settled layer keeps
  // the outgoing cover latched (`_settledArtSource`) while the
  // incoming layer fades over it once decoded — no one-frame
  // swap, no blank frame. Motion off latches the incoming cover
  // immediately (the fade's 0-duration landing does the same).
  readonly property string barArtUrl: root.adapter !== null
    ? String(root.adapter.currentArtworkUrl
      ?? (root._current !== null ? String(root._current.artworkUrl ?? "") : "")) : ""
  property string _barArtKey: ""
  property string _signalBarUrl: ""
  readonly property string barArtSource: {
    if (root._signalBarUrl !== "") return root._signalBarUrl
    const a = root.adapter
    if (a === null || a === undefined || root._current === null
        || typeof a.artworkFor !== "function") return ""
    const r = a.artworkFor(root._current, 128)
    return r !== null && r !== undefined ? String(r.url ?? "") : ""
  }

  function _ensureBarArt() {
    const a = root.adapter
    if (a === null || a === undefined || root._current === null
        || typeof a.artworkFor !== "function") return
    const r = a.artworkFor(root._current, 128)
    const k = r !== null && r !== undefined ? String(r.key ?? "") : ""
    if (k === root._barArtKey) return
    if (root._barArtKey !== "" && typeof a.releaseArtworkFor === "function")
      a.releaseArtworkFor(root._barArtKey, 128)
    root._barArtKey = k
    root._signalBarUrl = ""
    if (k !== "" && typeof a.ensureArtworkFor === "function")
      a.ensureArtworkFor(root._current, 128)
  }

  function _invalidateBarArt() {
    const a = root.adapter
    if (a !== null && a !== undefined && root._barArtKey !== ""
        && typeof a.invalidateArtworkFor === "function")
      a.invalidateArtworkFor(root._barArtKey, 128)
  }

  Component.onCompleted: root._ensureBarArt()
  on_CurrentChanged: root._ensureBarArt()
  onAdapterChanged: root._ensureBarArt()
  Component.onDestruction: {
    const a = root.adapter
    if (a !== null && a !== undefined && root._barArtKey !== ""
        && typeof a.releaseArtworkFor === "function")
      a.releaseArtworkFor(root._barArtKey, 128)
  }

  Connections {
    target: root.adapter
    ignoreUnknownSignals: true

    function onArtworkReady(key, url) {
      if (key === root._barArtKey) root._signalBarUrl = String(url ?? "")
    }
  }
  property string _settledArtSource: ""

  function _syncIncomingArt() {
    if (root.barArtSource === "") return
    if (root.barArtSource === root._settledArtSource) {
      artFade.stop()
      artTop.opacity = 0
      artTop.source = ""
      return
    }
    if (!MotionPolicy.enabled) {
      root._settledArtSource = root.barArtSource
      artTop.opacity = 0
      artTop.source = ""
      return
    }
    artFade.stop()
    artTop.opacity = 0
    artTop.source = root.barArtSource
  }

  onBarArtSourceChanged: root._syncIncomingArt()
  onBarArtUrlChanged: {
    if (root.barArtUrl !== "") return
    artFade.stop()
    artTop.opacity = 0
    artTop.source = ""
    root._settledArtSource = ""
  }

  // Long-title marquee: when the (unelided) title is wider than its
  // lane, it scrolls slowly inside the clipped viewport instead of
  // eliding. One animated value (titleViewport.scrollX) drives both
  // the text position and the two edge shadows, whose opacities are
  // pure functions of how much title is hidden on their side - so
  // a shadow exists exactly while its side is actually cut off.
  readonly property real _titleOverflowPx: Math.max(0,
    titleSizer.implicitWidth - titleViewport.width)
  readonly property bool titleOverflows: _titleOverflowPx > 0.5
  // Card marquee profile: the first/last 15% ease in/out, the
  // middle 70% runs linear at 35px/s (paced by policy).
  readonly property real _titleEasePx: _titleOverflowPx * 0.15
  readonly property real _titleMidPx: _titleOverflowPx * 0.7
  readonly property int _titleEaseMs: MotionPolicy.scaled(
    Math.max(30, Math.round(2 * _titleEasePx / 0.035)))
  readonly property int _titleMidMs: MotionPolicy.scaled(
    Math.max(30, Math.round(_titleMidPx / 0.035)))
  onTitleOverflowsChanged: {
    if (!root.titleOverflows) titleViewport.scrollX = 0
  }

  // Nothing transient renders inside the bar: play/seek activity
  // is silent here, and playback errors live in the window's
  // above-bar banner (see YtMusicWindow).
  implicitHeight: 76
  // Above the banner slider (z 1) so it slides out from behind us.
  z: 2
  color: Ui.solid("background_1")

  Rectangle {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    height: 1
    color: Ui.tint("foreground_1", 0.08)
  }

  // Left: now playing
  Row {
    id: leftGroup

    anchors.left: parent.left
    anchors.leftMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    width: 48 + Ui.m + root.infoColumnWidth
    spacing: Ui.m

    Rectangle {
      id: artBox

      anchors.verticalCenter: parent.verticalCenter
      width: 48
      height: 48
      radius: RoundingPolicy.radius
      color: Ui.solid("background_2")
      clip: true

      // Settled cover: latched, swapped only under the incoming
      // layer's completed fade (same pixmap at that point).
      Image {
        id: art

        anchors.fill: parent
        asynchronous: true
        cache: true
        retainWhileLoading: true
        visible: opacity > 0.01
        // Decode at the requested artwork edge (128, see
        // barArtSource) instead of the thumbnail's natural size.
        sourceSize.width: 128
        sourceSize.height: 128
        fillMode: Image.PreserveAspectCrop
        source: root._settledArtSource
        onStatusChanged: if (status === Image.Error)
          root._invalidateBarArt()
      }
      // Incoming cover: crossfades over the settled one on a
      // track switch instead of swapping in one frame.
      Image {
        id: artTop

        anchors.fill: parent
        visible: opacity > 0.01
        opacity: 0
        asynchronous: true
        cache: true
        sourceSize.width: 128
        sourceSize.height: 128
        fillMode: Image.PreserveAspectCrop
        onStatusChanged: {
          if (status === Image.Error)
            root._invalidateBarArt()
          else if (status === Image.Ready
              && String(artTop.source) === root.barArtSource
              && String(artTop.source) !== root._settledArtSource)
            artFade.restart()
        }
      }
      NumberAnimation {
        id: artFade

        target: artTop
        property: "opacity"
        from: 0
        to: 1
        duration: MotionPolicy.duration(Ui.fastMs)
        easing.type: Easing.OutCubic
        onFinished: {
          if (String(artTop.source) !== root.barArtSource) return
          root._settledArtSource = root.barArtSource
          artTop.opacity = 0
          artTop.source = ""
        }
      }
      Icon {
        anchors.centerIn: parent
        visible: art.source.toString() === "" && artTop.opacity <= 0.01
        name: "music-track"
        size: 20
        colorKey: "foreground_1"
        opacity: 0.5
      }

      // Enlarged view: only a track that actually has artwork
      // offers the click; the window hosts the overlay itself.
      MouseArea {
        id: artMouse

        anchors.fill: parent
        enabled: root.barArtSource !== ""
        cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
        onClicked: {
          const a = root.adapter
          if (a !== null && a !== undefined && typeof a.openArtwork === "function")
            a.openArtwork()
          else
            root.artworkClicked()
        }
      }
    }

    Column {
      id: infoColumn

      anchors.verticalCenter: parent.verticalCenter
      width: root.infoColumnWidth
      spacing: 1

      Row {
        width: parent.width
        spacing: Ui.s / 2

        // Explicit mark, same compact bordered E as the lists.
        Rectangle {
          id: barExplicitBadge

          anchors.verticalCenter: parent.verticalCenter
          visible: root.adapter !== null && root.adapter.currentTrack !== null
            && root.adapter.currentTrack.explicit === true
          implicitWidth: barExplicitText.implicitWidth + 8
          implicitHeight: 17
          radius: RoundingPolicy.radius
          color: "transparent"
          border.width: 1
          border.color: Ui.tint("foreground_1", 0.45)

          Text {
            id: barExplicitText

            anchors.centerIn: parent
            text: "E"
            color: Ui.tint("foreground_1", 0.65)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            font.bold: true
            textFormat: Text.PlainText
          }
          HoverHandler {
            id: barExplicitHover
            enabled: barExplicitBadge.visible
              && !VbContext.contextMenu.hoverBlocked
          }
          ToolTip {
            anchorItem: barExplicitBadge
            text: "Explicit"
            open: barExplicitHover.hovered
            side: "top"
          }
        }
        // Video mark: the recording glyph in the same compact
        // bordered square as the explicit badge, right beside
        // it. Pure indicator; both badges can show together.
        Rectangle {
          id: barVideoBadge

          anchors.verticalCenter: parent.verticalCenter
          visible: root.currentIsVideo && !root.songsOnly
          implicitWidth: 21
          implicitHeight: 17
          radius: RoundingPolicy.radius
          color: "transparent"
          border.width: 1
          border.color: Ui.tint("foreground_1", 0.45)

          Icon {
            anchors.centerIn: parent
            name: "recording"
            size: 15
            colorKey: "foreground_1"
            opacity: 0.65
          }
          HoverHandler {
            id: barVideoHover
            enabled: barVideoBadge.visible
              && !VbContext.contextMenu.hoverBlocked
          }
          ToolTip {
            anchorItem: barVideoBadge
            text: "Video"
            open: barVideoHover.hovered
            side: "top"
          }
        }
        // Title viewport: clipped lane the (possibly scrolling)
        // title moves inside; edge shadows paint over the cut ends.
        Item {
          id: titleViewport

          property real scrollX: 0

          width: parent.width
            - (barExplicitBadge.visible ? barExplicitBadge.implicitWidth + Ui.s / 2 : 0)
            - (barVideoBadge.visible ? barVideoBadge.implicitWidth + Ui.s / 2 : 0)
          height: titleText.implicitHeight
          clip: true

          // Natural-size sizer (never painted): the overflow verdict
          // and the scrolling width measure this, never the elided
          // lane, so there is no width/implicitWidth feedback loop.
          Text {
            id: titleSizer

            visible: false
            text: root.adapter !== null && root.adapter.currentTitle !== ""
              ? root.adapter.currentTitle : "Track"
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: root.adapter !== null
              && root.adapter.currentTrack !== null
          }

          Text {
            id: titleText

            x: titleViewport.scrollX
            width: root.titleOverflows ? titleSizer.implicitWidth : parent.width
            text: root.adapter !== null && root.adapter.currentTitle !== ""
              ? root.adapter.currentTitle : "Track"
            color: root.titleLinkHot ? Ui.solid("accent")
              : root.adapter !== null && root.adapter.currentTrack === null
                ? Ui.tint("foreground_1", 0.45) : Ui.solid("foreground_0")
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontM
            font.bold: root.adapter !== null
              && root.adapter.currentTrack !== null
            font.underline: root.titleLinkHot
            elide: root.titleOverflows ? Text.ElideNone : Text.ElideRight
            maximumLineCount: 1
            // A new track restarts the crawl from its start.
            onTextChanged: {
              titleViewport.scrollX = 0
              titleMarquee.restart()
            }
          }

          // Edge shadows: gradient fades in the bar's own ground
          // color, present exactly while title is cut off on that
          // side (opacity derived from the live scroll offset).
          Rectangle {
            id: titleShadowLeft

            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 24
            visible: opacity > 0
            opacity: root.titleOverflows
              ? Math.min(1, Math.max(0, -titleViewport.scrollX) / 24) : 0
            gradient: Gradient {
              orientation: Gradient.Horizontal

              GradientStop {
                position: 0
                color: Ui.solid("background_1")
              }
              GradientStop {
                position: 1
                color: Qt.rgba(Ui.solid("background_1").r,
                  Ui.solid("background_1").g, Ui.solid("background_1").b, 0)
              }
            }
          }
          Rectangle {
            id: titleShadowRight

            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 24
            visible: opacity > 0
            opacity: root.titleOverflows
              ? Math.min(1, Math.max(0,
                  (root._titleOverflowPx + titleViewport.scrollX) / 24)) : 0
            gradient: Gradient {
              orientation: Gradient.Horizontal

              GradientStop {
                position: 0
                color: Qt.rgba(Ui.solid("background_1").r,
                  Ui.solid("background_1").g, Ui.solid("background_1").b, 0)
              }
              GradientStop {
                position: 1
                color: Ui.solid("background_1")
              }
            }
          }

          // The card marquee cycle, hover-gated: hold 300ms,
          // ease in, linear middle at reading speed, ease out,
          // hold 300ms, back the same way, repeat while hovered.
          // Leaving glides back to the start.
          SequentialAnimation on scrollX {
            id: titleMarquee

            running: root.titleOverflows && MotionPolicy.enabled
              && titleMouse.containsMouse
              && !VbContext.contextMenu.hoverBlocked
            loops: Animation.Infinite

            PauseAnimation { duration: MotionPolicy.scaled(300) }
            NumberAnimation {
              to: -root._titleEasePx
              duration: root._titleEaseMs
              easing.type: Easing.InQuad
            }
            NumberAnimation {
              to: -(root._titleEasePx + root._titleMidPx)
              duration: root._titleMidMs
              easing.type: Easing.Linear
            }
            NumberAnimation {
              to: -root._titleOverflowPx
              duration: root._titleEaseMs
              easing.type: Easing.OutQuad
            }
            PauseAnimation { duration: MotionPolicy.scaled(300) }
            NumberAnimation {
              to: -root._titleOverflowPx + root._titleEasePx
              duration: root._titleEaseMs
              easing.type: Easing.InQuad
            }
            NumberAnimation {
              to: -root._titleEasePx
              duration: root._titleMidMs
              easing.type: Easing.Linear
            }
            NumberAnimation {
              to: 0
              duration: root._titleEaseMs
              easing.type: Easing.OutQuad
            }
          }
          NumberAnimation {
            id: titleReturn

            target: titleViewport
            property: "scrollX"
            to: 0
            duration: MotionPolicy.duration(Ui.fastMs)
            easing.type: Easing.OutCubic
          }
          Connections {
            target: titleMouse

            function onHoveredChanged() {
              if (!titleMouse.containsMouse) {
                titleMarquee.stop()
                titleReturn.duration = Math.max(1,
                  Math.round(Math.abs(titleViewport.scrollX) / 0.035))
                titleReturn.start()
              }
            }
          }

          // Hit area is the whole title lane; the flanking badges
          // stay inert, and proxies above it don't block the click.
          MouseArea {
            id: titleMouse

            anchors.fill: parent
            // Left: open the track page. Right: its context menu.
            enabled: root.adapter !== null
              && root.adapter.currentTrack !== null
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            hoverEnabled: true
            cursorShape: root.titleClickable && containsMouse
              ? Qt.PointingHandCursor : Qt.ArrowCursor
            onClicked: (mouse) => {
              if (root.adapter === null) return
              if (mouse.button === Qt.RightButton) {
                const a = root.adapter
                if (typeof a.itemMenuRequested === "function")
                  a.itemMenuRequested(
                    root.adapter.currentTrack,
                    [root.adapter.currentTrack], titleMouse, mouse.x, mouse.y)
                else
                  root.itemMenuRequested(
                    root.adapter.currentTrack,
                    [root.adapter.currentTrack], titleMouse, mouse.x, mouse.y)
                return
              }
              if (root.titleDestination === null) return
              if (String(root.titleDestination.kind ?? "") === "track")
                root._call("openPage", [root.titleDestination])
              else
                root._call("openItem", [root.titleDestination])
            }
          }
        }
      }
      ArtistLine {
        id: artistLine

        width: parent.width
        adapter: root.adapter
        track: root.adapter !== null ? root.adapter.currentTrack : null
        mutedPlaceholder: root.adapter === null
          || root.adapter.currentTrack === null
        onContextRequested: function(segment, anchor, x, y) {
          const item = {
            kind: "artist", id: String(segment.id ?? ""),
            title: String(segment.name ?? ""),
            channelId: String(segment.id ?? ""),
            actions: ["open", "copyLink"] }
          const a = root.adapter
          if (a !== null && a !== undefined
              && typeof a.itemMenuRequested === "function")
            a.itemMenuRequested(item, [], anchor, x, y)
          else
            root.itemMenuRequested(item, [], anchor, x, y)
        }
      }
    }
  }

  // Right: item actions, queue toggle and optional volume
  Row {
    id: rightGroup

    anchors.right: parent.right
    anchors.rightMargin: Ui.m
    anchors.verticalCenter: parent.verticalCenter
    // Visible controls plus gaps: the slider yields each conditional
    // slot's 36px (28 + gap) and the whole cluster shrinks when the
    // volume lanes are hidden (YT Music), keeping the queue button
    // flush with the right margin.
    width: {
      let total = 0
      let count = 0
      for (let i = 0; i < rightGroup.children.length; ++i) {
        const child = rightGroup.children[i]
        if (!child.visible) continue
        total += child.width
        count += 1
      }
      return total + Math.max(0, count - 1) * rightGroup.spacing
    }
    spacing: Ui.s

    // Downloaded slot: first in the right cluster. A real
    // download button normally; when the track already plays from
    // the download index, a disabled accent checkmark (hover
    // tooltip "Downloaded").
    Item {
      id: downloadedSlot

      anchors.verticalCenter: parent.verticalCenter
      visible: root.adapter !== null
        && root.adapter.currentTrack !== null
        && (root.currentDownloaded || root.downloadActiveForCurrent
          || root.canDownloadCurrent)
      width: 28
      height: 28

      Item {
        anchors.centerIn: parent
        width: 28
        height: 28
        opacity: root.currentDownloaded ? 1 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        // Already downloaded: the default download glyph, accent
        // colored but disabled (no click, dimmed by the button's
        // own disabled treatment).
        IconButton {
          anchors.centerIn: parent
          enabled: false
          name: "download"
          slotSize: 28
          iconSize: 15
          flat: true
          takesFocus: false
          colorKey: "accent"
        }
        HoverHandler {
          id: downloadedHover
          enabled: root.currentDownloaded
            && !VbContext.contextMenu.hoverBlocked
        }

        ToolTip {
          anchorItem: downloadedSlot
          text: "Downloaded"
          open: downloadedHover.hovered
          side: "bottom"
        }
      }
      Item {
        anchors.centerIn: parent
        width: 28
        height: 28
        visible: opacity > 0.01
        opacity: root.currentDownloaded ? 0 : 1
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }

        IconButton {
          anchors.centerIn: parent
          actionable: !root.downloadActiveForCurrent
        name: "download"
        slotSize: 28
        iconSize: 15
        flat: true
        takesFocus: false
        colorKey: "foreground_1"
        hoverColorKey: "accent"
          tipText: root.downloadActiveForCurrent ? "Downloading…" : "Download"
          tipSide: "bottom"
          onClicked: if (root.adapter !== null
              && root.adapter.currentTrack !== null
              && typeof root.adapter.downloadTracks === "function")
            root.adapter.downloadTracks([root.adapter.currentTrack])
        }
      }
      // Busy sweep while this track's download is queued/
      // transferring (disabled button underneath keeps the glyph).
      IconSweep {
        anchors.centerIn: parent
        canvas: 15
        iconName: "download"
        active: root.downloadActiveForCurrent && !root.currentDownloaded
      }
    }

    // Dislike: beside Like, same availability story —
    // known-state gated, signed out greyed with its reason.
    IconButton {
      id: dislikeButton
      objectName: "ytMusicDislikeButton"

      anchors.verticalCenter: parent.verticalCenter
      visible: root.adapter?.canDislike === true
      name: "thumbs-down"
      slotSize: 28
      iconSize: 16
      flat: true
      takesFocus: false
      colorKey: root.adapter !== null && root.adapter.disliked
        ? "red" : "foreground_1"
      tipText: root.adapter !== null && root.adapter.disliked
        ? "Remove dislike" : "Dislike"
      disabledTip: root.adapter !== null
        && root.adapter.accountWrites !== true
        ? String(root.adapter.signInRequiredReason ?? "") : ""
      tipSide: "bottom"
      actionable: root.adapter !== null && root.adapter.dislikedKnown
        && root.adapter.currentTrack !== null
        && String(root.adapter.currentTrack.id ?? "") !== ""
      onClicked: if (root.adapter !== null && root.adapter.currentTrack !== null
          && typeof root.adapter.setDisliked === "function")
        root.adapter.setDisliked(
          String(root.adapter.currentTrack.id ?? ""),
          !root.adapter.disliked)
    }
    // Library like: first in the right cluster, always
    // visible — signed out it sits greyed with the sign-in reason
    // as its tip. Liked is the genuinely filled heart glyph in
    // red; unliked/unknown stay the outline heart.
    IconButton {
      id: likeButton
      objectName: "ytMusicLikeButton"

      anchors.verticalCenter: parent.verticalCenter
      visible: root.adapter?.canLike === true
      name: root.adapter !== null && root.adapter.liked
        ? "heart-filled" : "heart"
      slotSize: 28
      iconSize: 16
      flat: true
      takesFocus: false
      colorKey: root.adapter !== null && root.adapter.liked
        ? "red" : "foreground_1"
      tipText: root.adapter !== null && root.adapter.liked
        ? "Unlike" : "Like"
      disabledTip: root.adapter !== null
        && root.adapter.accountWrites !== true
        ? String(root.adapter.signInRequiredReason ?? "") : ""
      tipSide: "bottom"
      actionable: root.adapter !== null && root.adapter.likedKnown
        && root.adapter.currentTrack !== null
        && String(root.adapter.currentTrack.id ?? "") !== ""
      onClicked: if (root.adapter !== null && root.adapter.currentTrack !== null
          && typeof root.adapter.setLiked === "function")
        root.adapter.setLiked(
          String(root.adapter.currentTrack.id ?? ""),
          !root.adapter.liked)
    }
    IconButton {
      id: lyricsButton
      objectName: "ytMusicLyricsButton"

      anchors.verticalCenter: parent.verticalCenter
      name: "lyrics"
      slotSize: 28
      iconSize: 14
      flat: true
      takesFocus: false
      // The glyph itself takes the accent while the panel is open
      // (selected alone only tints the ground); idle keeps the
      // default ink.
      colorKey: root.adapter !== null && root.adapter.lyricsVisible
        ? "accent" : "foreground_0"
      tipText: "Lyrics (Ctrl+L)"
      disabledTip: root.currentIsPodcastEpisode
          && !(root.adapter !== null && root.adapter.lyricsVisible)
        ? "Lyrics unavailable for podcasts" : ""
      tipSide: "bottom"
      selected: root.adapter !== null && root.adapter.lyricsVisible
      // The pane's unavailable semantics, mirrored at controller
      // level: a track with no lyrics dims the pad and refuses the
      // open (closing an already-open panel always stays allowed).
      // Podcast/episode playback dims it the same way.
      actionable: root.adapter !== null && !root.adapter.idleEmpty
        && (root.adapter.lyricsVisible
            || (!root.currentIsPodcastEpisode
                && !root.adapter.lyricsUnavailable))
      onClicked: root._call("toggleLyrics", [])
    }
    IconButton {
      objectName: "ytMusicQueueButton"

      anchors.verticalCenter: parent.verticalCenter
      name: "list-music"
      slotSize: 28
      iconSize: 14
      flat: true
      takesFocus: false
      // Same accent-glyph treatment as the lyrics button: the glyph
      // itself takes the accent while the panel toggle is on.
      colorKey: root.adapter !== null && root.adapter.queuePanelPref
        ? "accent" : "foreground_0"
      tipText: "Queue"
      disabledTip: root.queueEmpty
          && !(root.adapter !== null && root.adapter.queuePanelOpen)
        ? "Queue is empty" : ""
      tipSide: "bottom"
      selected: root.adapter !== null && root.adapter.queuePanelPref
      // Empty queue + panel hidden: nothing to show, stay inert
      // (an open panel always stays closable).
      actionable: root.adapter === null || root.adapter.queuePanelOpen
        || !root.queueEmpty
      onClicked: root._call("toggleQueuePanel", [])
    }
    IconButton {
      id: volumeButton

      anchors.verticalCenter: parent.verticalCenter
      visible: root.volumeControl
      name: DeviceIcons.volumeIconFor(root._volume01, root._volumeMuted)
      dimTiers: DeviceIcons.volumeDimTiersFor(root._volume01, root._volumeMuted)
      accentKey: DeviceIcons.silentFor(root._volume01, root._volumeMuted)
        ? "red" : ""
      slotSize: 28
      iconSize: 15
      flat: true
      takesFocus: false
      colorKey: "foreground_1"
      tipText: root._volumeMuted || root._volume01 <= 0 ? "Unmute" : "Mute"
      tipSide: "bottom"
      actionable: root.adapter !== null && root.adapter.backendReady
      onClicked: root._call("toggleMute", [])

      WheelHandler {
        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
        onWheel: event => {
          if (event.angleDelta.y === 0) return
          const a = root.adapter
          if (a !== null && a !== undefined
              && typeof a.adjustVolume === "function")
            a.adjustVolume(event.angleDelta.y > 0 ? 5 : -5)
          else
            root._call("setVolume01", [Math.max(0, Math.min(1,
              root._volume01 + (event.angleDelta.y > 0 ? 0.05 : -0.05)))])
          event.accepted = true
        }
      }
    }
    SliderRow {
      id: volumeLane

      anchors.verticalCenter: parent.verticalCenter
      visible: root.volumeControl
      // The lane absorbs every conditional slot (download state,
      // dislike) so the volume cluster never overflows.
      width: 204 - (downloadedSlot.visible ? 36 : 0) - 36
        + (dislikeButton.visible ? 0 : 36) + (likeButton.visible ? 0 : 36)
      trackOnly: true
      height: 10
      implicitHeight: 10
      hitHeight: 18
      showFocusRing: false
      jumpOnPress: false
      wheelStep: 0.05
      from: 0
      to: 1
      step: 0.01
      value: root._volume01
      muted: root._volumeMuted
      interactive: root.adapter !== null && root.adapter.backendReady
      onMoved: function(level) {
        root._call("setVolume01", [level])
      }

      // Hover tracking only (no buttons): feeds the following
      // percent tooltip below, mpd-player style.
      MouseArea {
        id: volumeHoverArea

        anchors.fill: parent
        hoverEnabled: true
        acceptedButtons: Qt.NoButton
        cursorShape: volumeLane.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor
        onContainsMouseChanged: {
          if (containsMouse) {
            const p = volumeLane.mapToItem(root, mouseX, mouseY)
            root._volTipX = p.x
            root._volTipY = p.y
          }
        }
        onPositionChanged: mouse => {
          const p = volumeLane.mapToItem(root, mouse.x, mouse.y)
          root._volTipX = p.x
          root._volTipY = p.y
        }
      }
    }
  }

  // Following volume tooltip: tracks the cursor along the slider
  // lane and shows the level as a percent (mpd-player pattern).
  property real _volTipX: 0
  property real _volTipY: 0

  Rectangle {
    id: volumeTip

    // Directly above the cursor, like every other tooltip.
    y: root._volTipY - height - Ui.s
    x: Math.max(4, Math.min(root.width - width - 4, root._volTipX - width / 2))
    width: volTipText.implicitWidth + 2 * Ui.s
    height: volTipText.implicitHeight + 2 * Ui.s
    radius: RoundingPolicy.radius
    color: Ui.solid("background_0")
    border.width: 1
    border.color: Ui.mix("background_2", "background_3", 0.45)
    opacity: root.volumeControl && volumeHoverArea.containsMouse
      && !VbContext.contextMenu.hoverBlocked
      && root.adapter !== null ? 1 : 0
    visible: opacity > 0.01
    z: 30

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs }
    }

    Text {
      id: volTipText

      anchors.centerIn: parent
      text: root.adapter !== null
        ? (root._volumeMuted ? "Muted" : Math.round(root._volume01 * 100) + "%") : ""
      color: Ui.solid("foreground_0")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
    }
  }

  // Centre: transport and seek. The transport row is centered in
  // the space between the top border and the seek row (its area
  // stretches top-to-seek-top; buttons center inside it), and the
  // seek row rides 8px above the bottom edge.
  Item {
    id: centreGroup

    // Dead-center in the bar itself, not between the side groups
    // (their unequal widths used to shift transport+seek right).
    anchors.horizontalCenter: parent.horizontalCenter
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: Math.min(680, Math.max(200,
      root.width - leftGroup.width - rightGroup.width - 32))

    Row {
      anchors.horizontalCenter: parent.horizontalCenter
      anchors.top: parent.top
      anchors.bottom: seekRow.top
      spacing: 6

      IconButton {
        anchors.verticalCenter: parent.verticalCenter
        name: "shuffle"
        slotSize: 32
        iconSize: 16
        flat: true
        takesFocus: false
        tipText: "Shuffle"
        tipSide: "bottom"
        selected: root.adapter !== null && root.adapter.shuffle
        colorKey: root.adapter !== null && root.adapter.shuffle
          ? "accent" : "foreground_0"
        actionable: root.adapter !== null && root.adapter.backendReady
          && !root.adapter.idleEmpty
        onClicked: root._call("toggleShuffle", [])
      }
      IconButton {
        anchors.verticalCenter: parent.verticalCenter
        name: "skip-back"
        slotSize: 32
        iconSize: 17
        flat: true
        takesFocus: false
        tipText: "Previous"
        tipSide: "bottom"
        actionable: root.adapter !== null && root.adapter.backendReady && root.adapter.canPlay && !root.adapter.idleEmpty
        onClicked: root._call("previousTrack", [])
      }
      IconButton {
        objectName: "ytMusicPlayButton"

        anchors.verticalCenter: parent.verticalCenter
        name: root._playGlyphPause ? "pause" : "play"
        slotSize: 36
        iconSize: 17
        flat: true
        // Grayed while loading ahead; the glyph keeps the
        // intent (pause when the seek started from playing).
        color: root._playBusy ? Ui.tint("foreground_1", 0.35)
          : Ui.solid("accent")
        colorKey: root._playBusy ? "foreground_0" : "background_0"
        tipText: root._playGlyphPause ? "Pause" : "Play"
        disabledTip: root._playBusy ? "Loading…" : ""
        tipSide: "bottom"
        takesFocus: false
        focusRing: false
        actionable: root.adapter !== null && root.adapter.currentTrack !== null
          && !root.adapter.idleEmpty
          && (root.adapter.canPlay || root.adapter.isPlaying)
          && !root._playBusy
        onClicked: root._call("togglePlay", [])
      }
      IconButton {
        anchors.verticalCenter: parent.verticalCenter
        name: "skip-forward"
        slotSize: 32
        iconSize: 17
        flat: true
        takesFocus: false
        tipText: "Next"
        tipSide: "bottom"
        actionable: root.adapter !== null && root.adapter.backendReady && root.adapter.canPlay && !root.adapter.idleEmpty
        onClicked: root._call("nextTrack", [])
      }
      IconButton {
        anchors.verticalCenter: parent.verticalCenter
        name: root.adapter !== null && root.adapter.repeat === "one" ? "repeat-1" : "repeat"
        slotSize: 32
        iconSize: 16
        flat: true
        takesFocus: false
        tipText: root.adapter !== null && root.adapter.repeat !== "off"
          ? "Repeat: " + root.adapter.repeat : "Repeat"
        tipSide: "bottom"
        selected: root.adapter !== null && root.adapter.repeat !== "off"
        colorKey: root.adapter !== null && root.adapter.repeat !== "off"
          ? "accent" : "foreground_0"
        actionable: root.adapter !== null && root.adapter.backendReady
          && !root.adapter.idleEmpty
        onClicked: root._call("cycleRepeat", [])
      }
    }

    Row {
      id: seekRow

      anchors.horizontalCenter: parent.horizontalCenter
      anchors.bottom: parent.bottom
      anchors.bottomMargin: 8
      width: Math.min(680, parent.width)
      spacing: Ui.s

      readonly property bool showTimes: root.width > 900

      Text {
        anchors.verticalCenter: parent.verticalCenter
        width: 40
        visible: parent.showTimes
        horizontalAlignment: Text.AlignRight
        text: root.adapter !== null ? root._fmt(root.adapter.position) : "0:00"
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      SliderRow {
        id: seekSlider

        anchors.verticalCenter: parent.verticalCenter
        width: parent.width - (parent.showTimes ? 88 : 0)
        trackOnly: true
        // YouTube-style raised groove; while ahead of the buffer
        // the elapsed fill becomes the moving barber pole.
        trackColor: Ui.solid("background_3")
        bufferedRatio: root.adapter !== null
            && root.adapter.durationSec > 0
          ? Math.max(0, Math.min(1,
              root.adapter.bufferedEndSec
                / root.adapter.durationSec))
          : -1
        // The whole load-ahead span: seeking (the long remote
        // relocation), resolving, and the final buffering fill —
        // gating on buffering alone showed the pole only at the end.
        busy: root.adapter !== null && root.adapter.playbackBusy
        height: 7
        implicitHeight: 7
        hitHeight: 20
        showFocusRing: false
        commitOnRelease: true
        from: 0
        to: root.adapter !== null && root.adapter.durationSec > 0
          ? root.adapter.durationSec : 1
        step: 1
        // Zero duration (restored entries) must rest at 0, never
        // clamp a real position against the fallback max as full.
        value: root.adapter !== null && root.adapter.durationSec > 0
          ? root.adapter.position : 0
        interactive: root.adapter !== null && root.adapter.seekable
          && root.adapter.durationSec > 0 && !root.adapter.idleEmpty
        opacity: root.adapter !== null && root.adapter.idleEmpty
          ? Ui.disabledOpacity : 1
        onMoved: function(seconds) {
          root._call("seekTo", [seconds])
        }
      }
      Text {
        anchors.verticalCenter: parent.verticalCenter
        width: 40
        visible: parent.showTimes
        text: root.adapter !== null ? root._fmt(root.adapter.durationSec) : "0:00"
        color: Ui.tint("foreground_1", 0.6)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
    }

  }
}
