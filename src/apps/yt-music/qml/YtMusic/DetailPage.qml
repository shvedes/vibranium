pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0

// Artist / album / playlist detail: header with artwork and a
// Play-all action, related cards (e.g. an artist's albums) as a
// flow, then the track list. All facts come from the controller's
// fenced detail reply.
Item {
  id: root

  property YtMusicController controller: null

  readonly property var skeletonItem: detailSkeleton
  readonly property var flickItem: flick
  readonly property bool skeletonShown: detailSkeleton.visible
  // While the first reply is in flight the sections area is the
  // skeleton below; the header swaps to its skeleton twin too.
  readonly property bool skeletonPhase: root.controller !== null
    && root.controller.detailLoading
    && root.controller.detailSections.length === 0

  // Owned playlists load their suggestions once the header facts
  // land (editable); anything else clears the batch.
  function _maybeLoadSuggestions() {
    if (root.controller === null) return
    if (root.detailKind === "playlist"
        && root.detailInfo.editable === true)
      root.controller.loadSuggestions(root.detailItem)
    else if (root.detailKind !== "playlist")
      root.controller.clearSuggestions()
    // Playlist page whose header facts have not landed (or are
    // being republished in place): keep the loaded batch — its
    // load guard is keyed by playlist id, and clearing here would
    // force a redundant suggestions re-browse on every in-place
    // info update (remove/add trackCount publishes).
  }

  onDetailItemChanged: {
    root._maybeLoadSuggestions()
    deleteConfirm.close()
  }
  onDetailInfoChanged: root._maybeLoadSuggestions()

  readonly property var detailItem: root.controller !== null ? root.controller.detailItem : null
  // Cover size follows the neighbour meta column's exact height
  // (clamped), so the title/meta/buttons block always sits fully
  // beside the cover - never above or below its edges. Meta lines
  // are single-line fixed heights, so this cannot feed back into
  // the meta width it is subtracted from.
  // Collection headers (album/single/EP/playlist) run the hero at
  // 1.3x: cover and the meta text beside it scale together, the
  // cover following the scaled meta block's height as before.
  readonly property real coverScale: (root.detailKind === "album"
    || root.detailKind === "playlist") ? 1.3 : 1
  readonly property real detailCoverSize: Math.min(264 * root.coverScale,
    Math.max(132 * root.coverScale, collectionMeta.implicitHeight))
  readonly property string detailKind: root.detailItem !== null
    ? String(root.detailItem.kind ?? "") : ""

  // Artist facts from the browse reply's `info` (monthly audience
  // listeners; descriptions are intentionally not shown).
  readonly property var detailInfo: {
    const detail = root.controller !== null ? root.controller.detailView : null
    return detail !== null && detail.info !== null
      && detail.info !== undefined && typeof detail.info === "object"
      ? detail.info : ({})
  }
  readonly property string monthlyListenersText: {
    const text = String(root.detailInfo.monthlyListenersText ?? "")
    if (text !== "") return text
    const count = Number(root.detailInfo.monthlyListeners ?? 0) || 0
    return count > 0 ? count + " monthly listeners" : ""
  }
  // Collection header facts (backend info, all optional): owner,
  // year, views, likes, track count, total duration. Counts line
  // joins whichever facts the surface reported, nothing invented.
  readonly property string ownerName: (root.detailKind === "album"
    || root.detailKind === "playlist")
    ? String(root.detailInfo.owner ?? "") : ""
  readonly property string ownerId: (root.detailKind === "album"
    || root.detailKind === "playlist")
    ? String(root.detailInfo.ownerId ?? "") : ""
  // Release type exactly as the backend parsed it from the header
  // subtitle ("Single"/"EP"/"Album"/"Playlist"); the browse kind
  // alone would mislabel a single/EP page as "Album".
  readonly property string detailTypeLabel: {
    const t = String(root.detailInfo.type ?? "")
    if (t !== "")
      return t === "ep" ? "EP" : t.charAt(0).toUpperCase() + t.slice(1)
    return root.detailKind !== ""
      ? root.detailKind.charAt(0).toUpperCase() + root.detailKind.slice(1) : ""
  }
  readonly property int collectionYear: (root.detailKind === "album"
    || root.detailKind === "playlist")
    ? (Number(root.detailInfo.year ?? 0) || 0) : 0
  // Library save for the open album/playlist: backend
  // info.libraryTarget + inLibrary; a confirmed toggle flips the
  // id-keyed local override until libraryChanged reloads the page.
  property var _librarySavedOverride: ({})
  readonly property string libraryTarget: (root.detailKind === "album"
    || root.detailKind === "playlist")
    ? String(root.detailInfo.libraryTarget ?? "") : ""
  readonly property bool librarySaved: {
    const d = root.detailItem !== null ? String(root.detailItem.id ?? "") : ""
    if (d !== "" && root._librarySavedOverride.id === d)
      return root._librarySavedOverride.saved === true
    if (root.detailInfo.inLibrary === true) return true
    // The header toggle parse misses some saved playlists
    // (catalog OLAK saves): warm-list membership is the fact.
    return root.controller !== null && d !== ""
      && root.controller.playlistInLibrary(d)
  }
  // Two-stage playlist delete on the shared ConfirmStage machine
  // (the menu library's pattern): the header button's first press
  // arms straight to the armed stage (the single-stage mapping the
  // menu Entry uses), the next press executes. Opening another
  // page closes it.
  ConfirmStage { id: deleteConfirm }

  readonly property bool deleteArmed: deleteConfirm.stageFor(
    root.detailItem !== null ? String(root.detailItem.id ?? "") : "") >= 2

  // Artist subscribe state: backend info.channelId +
  // subscribed (known only); a confirmed toggle flips the
  // channel-keyed local override until libraryChanged reloads.
  property var _subscribedOverride: ({})
  readonly property string channelId: root.detailKind === "artist"
    ? String(root.detailInfo.channelId ?? "") : ""
  readonly property bool subscribedKnown: root.detailKind === "artist"
    && root.detailInfo.subscribed !== undefined
  readonly property bool subscribed: {
    if (root.channelId !== ""
        && root._subscribedOverride.channelId === root.channelId)
      return root._subscribedOverride.subscribed === true
    return root.detailInfo.subscribed === true
  }
  readonly property int artistSongCount: root.controller !== null
    && root.detailItem !== null
    ? root.controller.artistTrackCount(String(root.detailItem.id ?? "")) : -1
  // Live per-collection download progress: the backend's
  // collections[browseId] entry for the open collection, or null
  // when it has none. Finished includes already-downloaded songs.
  readonly property var collectionDownload: root.controller !== null
    && root.detailItem !== null
    ? root.controller.collectionDownload(String(root.detailItem.id ?? ""))
    : null
  readonly property bool collectionPreparing: root.collectionDownload !== null
    && root.collectionDownload.preparing === true
  readonly property bool collectionRunning: root.collectionPreparing
    || (root.collectionDownload !== null
      && root.collectionDownload.running === true)
  readonly property bool collectionDownloaded: {
    const c = root.collectionDownload
    if (c === null || root.collectionRunning) return false
    const total = Number(c.total ?? 0) || 0
    return total > 0 && (Number(c.finished ?? 0) || 0) >= total
      && (Number(c.failed ?? 0) || 0) === 0
  }
  readonly property string collectionDownloadLabel: {
    const c = root.collectionDownload
    if (c === null)
      return root.detailKind === "artist" && root.artistSongCount > 0
        ? "Download (" + root.artistSongCount + ")" : "Download"
    if (c.preparing === true) return "Preparing…"
    const total = Number(c.total ?? 0) || 0
    const finished = Number(c.finished ?? 0) || 0
    const failed = Number(c.failed ?? 0) || 0
    const counts = (failed > 0 ? " · " + failed + " failed" : "")
    if (c.running === true)
      return "Downloading " + finished + "/" + total + counts
    if (root.collectionDownloaded) return "Downloaded"
    if (total > 0) return "Download " + finished + "/" + total + counts
    return "Download"
  }
  readonly property string collectionCountsText: {
    if (root.detailKind !== "album" && root.detailKind !== "playlist")
      return ""
    const parts = []
    const views = Number(root.detailInfo.views ?? 0) || 0
    if (views > 0) parts.push(root._fmtCompact(views) + " views")
    const likes = String(root.detailInfo.likesText ?? "")
    if (likes !== "") parts.push(likes)
    const count = Number(root.detailInfo.trackCount ?? 0) || 0
    const shown = count > 0 ? count
      : (root.controller !== null ? root.controller.detailTracks.length : 0)
    if (shown > 0) parts.push(shown === 1 ? "1 track" : shown + " tracks")
    const dur = String(root.detailInfo.durationText ?? "")
    if (dur !== "") parts.push(dur)
    return parts.join(" • ")
  }

  function _fmtCompact(v) {
    const units = [[1e9, "B"], [1e6, "M"], [1e3, "K"]]
    for (let i = 0; i < units.length; i++) {
      if (v >= units[i][0]) {
        let s = (v / units[i][0]).toFixed(1)
        if (s.endsWith(".0")) s = s.slice(0, -2)
        return s + units[i][1]
      }
    }
    return String(Math.round(v))
  }
  // Immersive artist banner: the page info's largest thumbnail
  // (parser artworkUrl picks max width; no distinct banner field
  // exists in evidenced shapes). Absent -> square header as before.
  readonly property string bannerUrl: root.detailKind === "artist"
    ? String(root.detailInfo.artworkUrl ?? "") : ""
  readonly property bool bannerActive: root.bannerUrl !== ""
  readonly property var bannerItem: artistBanner
  readonly property Item bannerTitleItem: stickyTitle.titleItem
  readonly property var bannerFadeItem: artistBannerFade
  readonly property var bannerArtItem: bannerArt
  readonly property var headerArtworkItem: headerArtworkBox
  readonly property var headerFallbackItem: headerFallbackIcon
  readonly property var headerArtItem: headerArt
  WheelBoost {
    speed: 0.7
    scrollTarget: flick
  }

  // Sections render in backend order (heading when titled, its own
  // tracks/cards beneath it) — never flattened across the page.
  Flickable {
    id: flick

    anchors.fill: parent
    clip: true
    interactive: false
    boundsBehavior: Flickable.StopAtBounds
    contentHeight: detailColumn.implicitHeight + 32

    Column {
      id: detailColumn

      x: 24
      y: 16
      width: parent.width - 48
      // With the banner name riding its fade, the meta lines below
      // must hug it (one cohesive block), not float under a gap.
      spacing: root.bannerActive ? 6 : 20

    Column {
      id: detailHeader

      width: parent.width
      spacing: 20

      // Artist banner: full-width immersive header image fading
      // into the page background (background_0, the AppWindow
      // surface; gradient stops mirror mpd-player's backdrop).
      // Cover fit, focal-aligned: banner subjects sit in the
      // source's upper-middle; the crop splits between the top
      // edge and the fade at the bottom (see bannerArt y).
      // Full-bleed past the page margins: the banner spans the
      // window width (column x + width compensating the 24px
      // inset), its meta block keeps the usual 24px inset.
      Item {
        id: artistBanner

        x: -24
        width: parent.width + 48
        // Artist banners all share one aspect (16:9): the height
        // derives from the full-bleed width, capped so the hero
        // never swallows the page; cover-crop engages only at cap.
        height: Math.min(600, Math.max(300, width * 9 / 16))
        visible: root.bannerActive && !root.skeletonPhase
        opacity: root.skeletonPhase ? 0 : 1
        // Clipped: the cover's overflow past the bottom edge crops
        // into the fade instead of painting over the content below
        // the banner; the top overflow crops at the window edge.
        clip: true

        Image {
          id: bannerArt

          readonly property real coverScale: implicitWidth > 0
            ? Math.max(parent.width / implicitWidth,
                parent.height / implicitHeight) : 0
          width: coverScale > 0 ? implicitWidth * coverScale : parent.width
          height: coverScale > 0 ? implicitHeight * coverScale : parent.height
          x: (parent.width - width) / 2
          // Focal alignment: banner subjects sit in the source's
          // upper-middle, so crop ~60% of the overflow at the
          // bottom (into the fade) and ~40% at the top - neither
          // heads cropped (bottom-aligned) nor subjects lost
          // entirely (top-aligned).
          y: (parent.height - height) * 0.6
          asynchronous: true
          cache: true
          fillMode: Image.PreserveAspectFit
          readonly property string bannerArtUrl: root.bannerUrl
          property string _wantedArtUrl: ""

          function _syncArtDemand() {
            if (root.controller === null) return
            const u = bannerArtUrl
            if (u === _wantedArtUrl) return
            if (_wantedArtUrl !== "")
              root.controller.releaseArtworkDemand(_wantedArtUrl, 768)
            _wantedArtUrl = u
            if (u !== "") root.controller.ensureArtwork(u, 768)
          }

          onBannerArtUrlChanged: _syncArtDemand()
          Component.onCompleted: _syncArtDemand()
          Component.onDestruction: {
            if (_wantedArtUrl !== "" && root.controller !== null)
              root.controller.releaseArtworkDemand(_wantedArtUrl, 768)
          }
          onStatusChanged: if (status === Image.Error
              && root.controller !== null)
            root.controller.invalidateArtwork(bannerArtUrl, 768)
          source: root.controller !== null
            ? root.controller.artworkSourceForUrl(bannerArtUrl, 768) : ""
          opacity: bannerArt.status === Image.Ready ? 1 : 0
          Behavior on opacity {
            enabled: MotionPolicy.enabled
            NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
          }
        }
        Rectangle {
          id: artistBannerFade

          // Spans the image's full (possibly overflowing) height so
          // the part above the container top is dimmed identically
          // — no undimmed seam patch at the page top.
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: bannerArt.top
          anchors.bottom: parent.bottom
          gradient: Gradient {
            GradientStop { position: 0; color: Ui.tint("background_0", 0.18) }
            GradientStop { position: 0.45; color: Ui.tint("background_0", 0.28) }
            GradientStop { position: 0.75; color: Ui.tint("background_0", 0.70) }
            GradientStop { position: 1; color: Ui.solid("background_0") }
          }
        }
        // Top shadow: solid page ground at the banner's top edge
        // fading into the image, so bright artwork never meets the
        // window edge in a hard seam.
        Rectangle {
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: parent.top
          height: 140
          gradient: Gradient {
            GradientStop { position: 0; color: Ui.solid("background_0") }
            GradientStop { position: 1
              color: Qt.rgba(Ui.solid("background_0").r,
                Ui.solid("background_0").g, Ui.solid("background_0").b, 0) }
          }
        }
        Item {
          id: bannerTitleSlot

          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          anchors.leftMargin: 24
          anchors.rightMargin: 24
          anchors.bottomMargin: 18
          height: stickyTitle.sourceHeight

          // Transform anchor directly under the monthly-audience
          // line (the sticky block renders over this slot); the
          // pinned bar's border rests here in the hero state.
          Item {
            objectName: "detailButtonsDivider"
            id: bannerButtonsDivider

            anchors.left: parent.left
            anchors.right: parent.right
            anchors.bottom: parent.bottom
            anchors.bottomMargin: -10
            height: 1
          }
        }
      }

      // Artist skeleton: the loaded page opens with the full-bleed
      // 520px banner, so the skeleton reserves that exact place -
      // sections below start at the scroll depth they will occupy
      // when the reply lands, instead of jumping down by ~400px.
      SkeletonBar {
        objectName: "artistBannerSkeleton"

        x: -24
        width: parent.width + 48
        height: Math.min(600, Math.max(300, width * 9 / 16))
        radius: 0
        visible: root.skeletonPhase && root.detailKind === "artist"
        pulse: true
        pulseIndex: 0
        tint: 0.10
      }

      // Skeleton header twin: same 132px artwork block (square —
      // the loaded header rounds every kind the same way), title
      // and subtitle bars, and the Play/Download button places.
      Row {
        width: parent.width
        spacing: 20
        visible: root.skeletonPhase && root.detailKind !== "artist"

        SkeletonBar {
          objectName: "detailArtworkSkeleton"

          width: root.detailCoverSize
          height: root.detailCoverSize
          radius: RoundingPolicy.radius
          pulse: true
          pulseIndex: 0
          tint: 0.10
        }
        Column {
          anchors.verticalCenter: parent.verticalCenter
          width: parent.width - root.detailCoverSize - 20
          spacing: 10

          SkeletonBar {
            width: Math.min(320, parent.width)
            height: 24
            pulse: true
            pulseIndex: 1
          }
          SkeletonBar {
            width: 180
            height: 12
            pulse: true
            pulseIndex: 2
            tint: 0.10
          }
          Row {
            spacing: Ui.s

            SkeletonBar {
              width: 92
              height: 28
              pulse: true
              pulseIndex: 3
            }
            SkeletonBar {
              width: 110
              height: 28
              pulse: true
              pulseIndex: 4
            }
          }
        }
      }

      Row {
        id: collectionHeader

        width: parent.width
        spacing: 20
        visible: !root.skeletonPhase
        // Hidden through the skeleton phase; swaps in with data.
        opacity: root.skeletonPhase ? 0 : 1

        Rectangle {
          id: headerArtworkBox

          width: root.detailCoverSize
          height: root.detailCoverSize
          visible: !root.bannerActive
          radius: RoundingPolicy.radius
          color: Ui.solid("background_2")
          clip: true

          Image {
            id: headerArt
            objectName: "detailHeaderArtwork"

            anchors.fill: parent
            asynchronous: true
            cache: true
            fillMode: Image.PreserveAspectCrop
            readonly property string headerArtUrl: {
              const pageArtwork = String(root.detailInfo.artworkUrl ?? "")
              const itemArtwork = String(root.detailItem?.artworkUrl ?? "")
              // An edited playlist keeps its original navigation item.
              if (root.detailKind === "playlist" && pageArtwork !== "")
                return pageArtwork
              return itemArtwork || pageArtwork
            }
            property string _wantedArtUrl: ""

            function _syncArtDemand() {
              if (root.controller === null) return
              const u = headerArtUrl
              if (u === _wantedArtUrl) return
              if (_wantedArtUrl !== "")
                root.controller.releaseArtworkDemand(_wantedArtUrl, 256)
              _wantedArtUrl = u
              if (u !== "") root.controller.ensureArtwork(u, 256)
            }

            onHeaderArtUrlChanged: _syncArtDemand()
            Component.onCompleted: _syncArtDemand()
            Component.onDestruction: {
              if (_wantedArtUrl !== "" && root.controller !== null)
                root.controller.releaseArtworkDemand(_wantedArtUrl, 256)
            }
            onStatusChanged: if (status === Image.Error
                && root.controller !== null)
              root.controller.invalidateArtwork(headerArtUrl, 256)
            sourceSize.width: 256
            sourceSize.height: 256
            source: root.controller !== null && root.detailItem !== null
              ? root.controller.artworkSourceForUrl(headerArtUrl, 256) : ""
            opacity: headerArt.status === Image.Ready ? 1 : 0
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
          }
          Icon {
            id: headerFallbackIcon

            anchors.centerIn: parent
            visible: headerArt.status !== Image.Ready
            name: root.detailKind === "artist" ? "music-artist"
              : root.detailKind === "album" ? "music-album" : "list"
            size: Math.max(32, Math.min(64,
              Math.round(root.detailCoverSize / 3.3)))
            colorKey: "foreground_1"
            opacity: 0.5
          }
          // Click to enlarge the cover in the window overlay.
          MouseArea {
            anchors.fill: parent
            enabled: headerArt.headerArtUrl !== ""
            cursorShape: Qt.ArrowCursor
            onClicked: if (root.controller !== null)
              root.controller.openArtworkUrl(headerArt.headerArtUrl)
          }
        }

        Column {
          id: collectionMeta

          anchors.verticalCenter: parent.verticalCenter
          width: root.bannerActive ? parent.width
            : parent.width - root.detailCoverSize - 20
          spacing: 6

          Item {
            id: flowTitleSlot

            width: parent.width
            height: stickyTitle.sourceHeight
            visible: !root.bannerActive
          }
          // Meta lines carry a leading glyph each (artist, kind,
          // counts, subtitle), scaled with the cover like the text.
          Row {
            visible: root.ownerName !== ""
            width: parent.width
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "user-artist"
              size: Math.round(14 * root.coverScale)
              colorKey: "foreground_1"
              opacity: 0.7
            }
            Text {
              id: ownerText

              anchors.verticalCenter: parent.verticalCenter
              width: Math.min(implicitWidth, parent.width - 24)
              text: root.ownerName
              color: ownerHover.hovered && root.ownerId !== ""
                ? Ui.solid("accent") : Ui.tint("foreground_0", 0.85)
              font.family: Ui.fontFamily
              font.pixelSize: Math.round(Ui.fontS * root.coverScale)
              font.underline: ownerHover.hovered && root.ownerId !== ""
              elide: Text.ElideRight
              maximumLineCount: 1

              HoverHandler {
                id: ownerHover
                enabled: root.ownerId !== ""
                  && !VbContext.contextMenu.hoverBlocked
                cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
              }
              MouseArea {
                anchors.fill: parent
                enabled: root.ownerId !== ""
                cursorShape: Qt.PointingHandCursor
                onClicked: if (root.controller !== null)
                  root.controller.openItem({ kind: "artist", id: root.ownerId,
                    title: root.ownerName })
              }
            }
          }
          // Album artist line (segmented per-artist links, same
          // component as the player panel).
          Row {
            visible: root.detailKind === "album"
              && String(root.detailInfo.artist ?? "") !== ""
              && (root.controller === null
                  || String(root.detailInfo.artistId ?? "")
                      !== root.controller.contextArtistId)
            width: parent.width
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "user-artist"
              size: Math.round(14 * root.coverScale)
              colorKey: "foreground_1"
              opacity: 0.7
            }
            ArtistLine {
              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - 24
              textScale: root.coverScale
              controller: root.controller
              track: ({ artist: String(root.detailInfo.artist ?? ""),
                        artistId: String(root.detailInfo.artistId ?? ""),
                        artists: root.detailInfo.artists ?? [] })
            }
          }
          Row {
            visible: root.detailTypeLabel !== "" && !root.bannerActive
            width: parent.width
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: root.detailKind === "album" ? "music-album" : "list"
              size: Math.round(14 * root.coverScale)
              colorKey: "foreground_1"
              opacity: 0.7
            }
            Text {
              objectName: "detailTypeText"

              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - 24
              text: root.detailTypeLabel
                + (root.collectionYear > 0 ? " • " + root.collectionYear : "")
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              // Same size as every other meta line (owner/counts/
              // subtitle all ride Ui.fontS at this scale).
              font.pixelSize: Math.round(Ui.fontS * root.coverScale)
              elide: Text.ElideRight
              maximumLineCount: 1
            }
          }
          Row {
            visible: root.collectionCountsText !== ""
            width: parent.width
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "music-track"
              size: Math.round(14 * root.coverScale)
              colorKey: "foreground_1"
              opacity: 0.7
            }
            Text {
              objectName: "detailCountsText"

              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - 24
              text: root.collectionCountsText
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Math.round(Ui.fontS * root.coverScale)
              elide: Text.ElideRight
              maximumLineCount: 1
            }
          }
          Row {
            visible: root.detailItem !== null
              && String(root.detailItem.subtitle ?? "") !== ""
            width: parent.width
            spacing: 6

            Icon {
              anchors.verticalCenter: parent.verticalCenter
              name: "info"
              size: Math.round(14 * root.coverScale)
              colorKey: "foreground_1"
              opacity: 0.7
            }
            Text {
              anchors.verticalCenter: parent.verticalCenter
              width: parent.width - 24
              text: root.detailItem !== null ? String(root.detailItem.subtitle ?? "") : ""
              color: Ui.tint("foreground_1", 0.55)
              font.family: Ui.fontFamily
              font.pixelSize: Math.round(Ui.fontS * root.coverScale)
              elide: Text.ElideRight
              maximumLineCount: 1
            }
          }
          // Divider above the buttons: invisible itself — the
          // sticky transform is anchored to its line (see above),
          // and the pinned bar's border appears only once stuck.
          Item {
            objectName: "detailButtonsDivider"
            id: buttonsDivider

            visible: !root.bannerActive
            width: parent.width
            height: 1
            anchors.topMargin: 12
            anchors.bottomMargin: 12
          }
          Row {
            spacing: Ui.s

            // Long library toggle, Subscribe-shaped: the label
            // carries the state (Add to library / In library).
            Button {
              objectName: "detailLibrarySaveButton"
              anchors.verticalCenter: parent.verticalCenter
              focusRing: false
              width: implicitWidth
              // Always on album/playlist pages: signed out it sits
              // greyed-safe below — the visible condition keeps the
              // signed-in shape (known target) and shows the inert
              // button whenever sign-in is the only thing missing.
              visible: (root.detailKind === "album" || root.detailKind === "playlist")
                && (root.controller === null || !root.controller.accountAuthenticated
                    || (root.controller.accountWrites
                        && root.libraryTarget !== ""
                        && root.detailInfo.inLibrary !== undefined))
              variant: root.librarySaved ? "primary" : "outline"
              label: root.librarySaved ? "In library" : "Add to library"
              icon: root.controller !== null && root.controller.librarySaveBusy
                ? "update" : root.librarySaved ? "heart-filled" : "heart"
              iconSpinning: root.controller !== null
                && root.controller.librarySaveBusy
              enabled: root.controller !== null
              disabledTip: root.controller !== null
                && !root.controller.accountAuthenticated
                ? root.controller.signInRequiredReason : ""
              tipSide: "bottom"
              actionable: root.controller !== null
                && root.controller.accountAuthenticated
                && root.libraryTarget !== ""
                && root.detailInfo.inLibrary !== undefined
                && !root.controller.librarySaveBusy
              onClicked: {
                if (root.controller === null || root.detailItem === null)
                  return
                const wasSaved = root.librarySaved
                const detailId = String(root.detailItem.id ?? "")
                root.controller.librarySave(root.libraryTarget, !wasSaved,
                  function(result, error) {
                    if (error === null || error === undefined)
                      root._librarySavedOverride = { id: detailId, saved: !wasSaved }
                  })
              }
            }
            Button {
              objectName: "detailPlayButton"
              readonly property bool alreadyUsed: root.controller !== null
                && root.controller.playActionUsed(String(root.detailItem?.kind ?? "playlist"),
                  String(root.detailItem?.id ?? ""))
              focusRing: false
              width: implicitWidth
              variant: "primary"
              accentColor: Ui.solid(alreadyUsed ? "foreground_1" : "accent")
              label: alreadyUsed ? "Playing" : "Play"
              icon: "play"
              textScale: root.detailKind === "artist" ? 1.3 : 1
              padH: root.detailKind === "artist" ? Ui.xl : Ui.l
              enabled: root.controller !== null
              actionable: root.controller !== null && root.controller.canPlay
                && !root.controller.collectionLoading && !alreadyUsed
                && (root.controller.detailTracks.length > 0 || root.controller.detailContinuation !== "")
              onClicked: if (root.controller !== null) root.controller.playDetail()
            }
            Button {
              objectName: "detailSubscribeButton"
              focusRing: false
              width: implicitWidth
              textScale: 1.3
              padH: Ui.xl
              // Same shape as the save heart: the signed-in shape
              // when identity is known, the inert button whenever
              // sign-in is the only thing missing.
              visible: root.detailKind === "artist"
                && root.controller !== null
                && (!root.controller.accountAuthenticated
                    || (root.controller.accountWrites
                        && root.channelId !== "" && root.subscribedKnown))
              variant: root.subscribed ? "primary" : "outline"
              label: root.subscribed ? "Subscribed" : "Subscribe"
              icon: root.controller !== null && root.controller.subscribeBusy
                ? "update" : root.subscribed ? "user-round-check" : "user-round-plus"
              iconSpinning: root.controller !== null
                && root.controller.subscribeBusy
              enabled: root.controller !== null
              disabledTip: root.controller !== null
                && !root.controller.accountAuthenticated
                ? root.controller.signInRequiredReason : ""
              tipSide: "bottom"
              actionable: root.controller !== null
                && root.controller.accountAuthenticated
                && root.channelId !== "" && root.subscribedKnown
                && !root.controller.subscribeBusy
              onClicked: {
                if (root.controller === null || root.detailItem === null)
                  return
                const was = root.subscribed
                const cid = root.channelId
                root.controller.subscribe(cid, !was,
                  String(root.detailItem.id ?? ""),
                  function(result, error) {
                    if (error === null || error === undefined)
                      root._subscribedOverride = { channelId: cid,
                        subscribed: !was }
                  })
              }
            }
            // Owned playlists only, gated on the editPlaylist
            // action (info.actions + snapshot availability): the
            // button shows exactly when the popup can submit.
            Button {
              objectName: "detailEditButton"
              focusRing: false
              width: implicitWidth
              visible: root.detailKind === "playlist"
                && root.controller !== null
                && root.controller.hasPageAction(root.detailInfo,
                    "editPlaylist")
              variant: "outline"
              label: "Edit"
              icon: "pencil"
              enabled: root.controller !== null
              tipSide: "bottom"
              actionable: root.controller !== null
                && root.controller.hasPageAction(root.detailInfo,
                    "editPlaylist")
                && !root.controller.librarySaveBusy
              onClicked: editPopup.open({
                id: root.detailItem.id,
                title: root.controller.detailTitle,
                artworkUrl: headerArt.headerArtUrl
              }, root.detailInfo)
            }
            // Delete the owned playlist, behind the two-stage
            // ConfirmStage confirm (arm to the armed stage, then
            // "Confirm delete"); gated on the deletePlaylist
            // action the same way. Success leaves the page in the
            // controller.
            Button {
              objectName: "detailDeletePlaylistButton"
              focusRing: false
              width: implicitWidth
              visible: root.detailKind === "playlist"
                && root.controller !== null
                && root.controller.hasPageAction(root.detailInfo,
                    "deletePlaylist")
              variant: "outline"
              danger: root.deleteArmed
              label: root.deleteArmed ? "Confirm delete"
                : "Delete playlist"
              icon: "trash"
              iconColorKey: "red"
              enabled: root.controller !== null
              tipSide: "bottom"
              actionable: root.controller !== null
                && root.controller.hasPageAction(root.detailInfo,
                    "deletePlaylist")
                && !root.controller.librarySaveBusy
              onClicked: {
                if (root.controller === null || root.detailItem === null)
                  return
                const pid = String(root.detailItem.id ?? "")
                if (!root.deleteArmed) {
                  // Single-stage mapping (menu library): arm and
                  // advance in the same press, landing directly on
                  // the armed stage the next press executes from.
                  deleteConfirm.arm(pid)
                  deleteConfirm.advance(pid)
                  return
                }
                if (deleteConfirm.advance(pid) !== "confirmed")
                  return
                deleteConfirm.close()
                root.controller.deletePlaylist(pid,
                  function(result, error) {
                    void result
                    void error
                  })
              }
            }
            Button {
              objectName: "collectionDownloadButton"
              focusRing: false
              width: implicitWidth
              textScale: root.detailKind === "artist" ? 1.3 : 1
              padH: root.detailKind === "artist" ? Ui.xl : Ui.l
              variant: "outline"
              selected: root.collectionDownloaded
              label: root.collectionDownloadLabel
              icon: root.collectionPreparing || root.collectionRunning
                ? "update"
                : root.collectionDownloaded ? "check" : "download"
              iconSpinning: root.collectionPreparing || root.collectionRunning
              enabled: root.detailItem !== null
                && String(root.detailItem.id ?? "") !== ""
                && (root.detailKind === "album" || root.detailKind === "playlist"
                  || root.detailKind === "artist")
              // Empty collections disable Download exactly like Play:
              // no loaded tracks and no continuation means there is
              // nothing to fetch.
              actionable: root.controller !== null
                && !root.controller.collectionLoading
                && (root.controller.detailTracks.length > 0
                    || root.controller.detailContinuation !== "")
                && !root.collectionPreparing && !root.collectionRunning
                && !root.collectionDownloaded
              onClicked: if (root.controller !== null && root.detailItem !== null)
                root.controller.downloadCollection(root.detailKind,
                  String(root.detailItem.id ?? ""))
            }
            // Shuffle / Mix (header radioId/shuffleId):
            // same radio browse the menus' Start radio uses.
            Button {
              focusRing: false
              width: implicitWidth
              textScale: root.detailKind === "artist" ? 1.3 : 1
              padH: root.detailKind === "artist" ? Ui.xl : Ui.l
              visible: String(root.detailInfo.shuffleId ?? "") !== ""
              variant: "outline"
              label: "Shuffle"
              icon: "shuffle"
              enabled: root.controller !== null
              actionable: root.controller !== null && root.controller.canPlay
                && !root.controller.collectionLoading
                && (root.controller.detailTracks.length > 0
                    || root.controller.detailContinuation !== "")
              onClicked: if (root.controller !== null)
                root.controller.startShuffled(root.detailInfo)
            }
            Button {
              objectName: "detailMixButton"
              readonly property string radioId: String(root.detailInfo.radioId ?? "")
              readonly property bool alreadyUsed: root.controller !== null
                && root.controller.playActionUsed("radio", radioId)
              focusRing: false
              width: implicitWidth
              textScale: root.detailKind === "artist" ? 1.3 : 1
              padH: root.detailKind === "artist" ? Ui.xl : Ui.l
              visible: radioId !== ""
              variant: "outline"
              label: alreadyUsed ? "Playing" : "Mix"
              icon: "radio-tower"
              enabled: root.controller !== null
              actionable: root.controller !== null && root.controller.canPlay
                && !root.controller.collectionLoading && !alreadyUsed
                && (root.controller.detailTracks.length > 0
                    || root.controller.detailContinuation !== "")
              onClicked: if (root.controller !== null)
                root.controller.playPageCollection("radio", radioId)
            }

          }
        }
      }

    }

    // Content-shaped skeleton under the (already real) header:
    // a section heading bar over track-row skeletons, in place of
    // the sections the moment they land.
    Column {
      id: detailSkeleton

      width: parent.width
      spacing: Ui.m
      visible: root.controller !== null && root.controller.detailLoading
        && root.controller.detailSections.length === 0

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

    Repeater {
      model: root.controller !== null ? root.controller.detailSections : []
      // Swaps in instantly with the data (no page-level opacity
      // animation: re-rendering the whole subtree per fade frame
      // was the swap hitch). Warm opens are already at opacity 1.
      opacity: root.skeletonPhase ? 0 : 1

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
        // Details-mode state for this section's track list only:
        // sorting never crosses sections, selection is one row.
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
        readonly property var visibleSortedTracks: root.controller !== null
          ? root.controller.visibleItems(sectionCol.sortedTracks)
          : sectionCol.sortedTracks
        // A section whose items are all hidden in place collapses
        // as a whole (after its rows/cards have collapsed).
        readonly property bool allHidden: root.controller !== null
          && root.controller.allItemsHidden(sectionCol.sectionItems)
        // Latch (see HomePage): leave the layout once the
        // collapsing children land at heading height.
        property bool _collapseDone: false
        onAllHiddenChanged: if (!sectionCol.allHidden)
          sectionCol._collapseDone = false
        onImplicitHeightChanged: if (sectionCol.allHidden
            && sectionCol.implicitHeight <= 120)
          sectionCol._collapseDone = true

        visible: !sectionCol.allHidden || !sectionCol._collapseDone
        // Owned-playlist reorder: editable header + the
        // editPlaylist action available, in loaded order only (a
        // sorted view has no backend order to move within).
        readonly property bool reorderable: root.detailKind === "playlist"
          && root.detailInfo.editable === true
          && sectionCol.sortColumn === ""
          && root.controller !== null
          && root.controller.snapshot.actions?.editPlaylist?.available === true

        function moveOwnedTrack(from, to) {
          if (root.controller === null || root.detailItem === null)
            return
          // Engine rows are the visible tracks (hidden rows are
          // collapsed out of the engine's geometry entirely).
          const tracks = sectionCol.visibleSortedTracks
          const moved = tracks[from]
          if (moved === null || moved === undefined) return
          // Final index `to`: the backend move-before successor is
          // the track after the destination when moving down
          // (removal shifts it into place), the destination track
          // itself when moving up, and absent at the end.
          let before = null
          if (to < tracks.length - 1)
            before = from < to ? tracks[to + 1] : tracks[to]
          root.controller.movePlaylistTrack(
            String(root.detailItem.id ?? ""), moved, before)
        }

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
          // List sections (track rows, e.g. Top songs) keep the
          // See-all button beside the title; card shelves end in
          // the Show-all tile instead.
          more: sectionCol.sectionCards.length === 0
            ? (sectionCol.modelData.more ?? null) : null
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
          id: cardFlow

          visible: sectionCol.sectionCards.length > 0
          width: parent.width
          spacing: 14
          // Cheap slot geometry for every card; the heavy
          // MediaCard (artwork included) loads only near the
          // viewport, like this page's track rows. The Flow's
          // layout (wrapping and height) is unchanged.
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
                  preferYearSubtitle: root.detailKind === "artist"
                  siblings: sectionCol.sectionCards
                }
              }
            }
          }
        }

        DetailsHeader {
          width: parent.width
          ctrl: root.controller
          tracks: sectionCol.sectionTracks
          visible: sectionCol.sectionTracks.length > 0
          gripW: sectionCol.reorderable ? 16 : 0
          sortColumn: sectionCol.sortColumn
          sortDescending: sectionCol.sortDescending
          onSortRequested: column => sectionCol.toggleSort(column)
        }

        Column {
          id: trackList

          width: parent.width
          spacing: 0
          readonly property real viewportTop: flick.contentY
            - detailColumn.y - sectionCol.y - trackList.y
          property bool positioned: false
          onPositioningComplete: positioned = true

          // Shared queue reorder engine (data-only path): rows are
          // this section's tracks, grips on the rows drive it, and
          // a drop moves the owned playlist backend-side (local
          // reorder + revert live in the controller write).
          ReorderableColumn {
            id: playlistReorder
            objectName: "playlistReorderColumn"

            visible: false
            rows: sectionCol.visibleSortedTracks
            rowHeight: 52
            rowGap: 0
            flickable: flick
            onMoved: function(from, to) {
              sectionCol.moveOwnedTrack(from, to)
            }
          }

          Repeater {
            model: sectionCol.sortedTracks
            onModelChanged: trackList.positioned = false

            delegate: Item {
              id: trackSlot

              required property var modelData
              required property int index

              readonly property bool hiddenItem: root.controller !== null
                && root.controller.isItemHidden(trackSlot.modelData)
              // Multi-disc albums: a "Disc N" heading above the first
              // track of each disc, in album order only (a sorted
              // view mixes discs). discNumber comes from the
              // controller's disc layout (albumDiscs).
              readonly property int discNumber: Number(trackSlot.modelData.discNumber ?? 0) || 0
              readonly property bool discStart: trackSlot.discNumber > 0
                && sectionCol.sortColumn === ""
                && (trackSlot.index === 0
                  || Number(sectionCol.sortedTracks[trackSlot.index - 1]?.discNumber ?? 0)
                    !== trackSlot.discNumber)
              readonly property int discHeaderHeight: trackSlot.discStart ? 40 : 0
              readonly property int rowHeight: trackSlot.hiddenItem ? 0
                : (String(trackSlot.modelData.itemType ?? "") === "episode"
                    || String(trackSlot.modelData.videoType ?? "") === "episode"
                    ? 84 : 52)
              // Keep the grabbed delegate alive during playlist autoscroll.
              readonly property bool dragging: sectionCol.reorderable
                && playlistReorder.dragActive
                && sectionCol.visibleSortedTracks[playlistReorder._from] === trackSlot.modelData
              readonly property bool nearViewport: trackList.positioned
                && trackSlot.y + trackSlot.height >= trackList.viewportTop - 240
                && trackSlot.y <= trackList.viewportTop + flick.height + 240

              // Hidden rows collapse by height/opacity binding.
              // No per-slot Behavior: at residency scale (2000
              // delegates recreated per page) per-row animation
              // objects are prohibitive; cards still animate.
              width: parent ? parent.width : 0
              height: trackSlot.discHeaderHeight + trackSlot.rowHeight
              visible: !trackSlot.hiddenItem || trackSlot.discStart
              // No clip: drag displacement moves the row's shift
              // host out of its slot (the queue's slots are
              // unclipped too); the dragged slot rides above.
              z: trackSlot.dragging ? 10 : 0

              Loader {
                active: trackSlot.discStart && trackSlot.nearViewport
                x: Ui.s
                height: trackSlot.discHeaderHeight

                sourceComponent: Row {
                  objectName: "detailDiscHeader"
                  spacing: Ui.s

                  Icon {
                    anchors.verticalCenter: parent.verticalCenter
                    name: "disc-3"
                    size: 16
                    colorKey: "foreground_1"
                    opacity: 0.7
                  }
                  Text {
                    anchors.verticalCenter: parent.verticalCenter
                    text: "Disc " + trackSlot.discNumber
                    color: Ui.tint("foreground_1", 0.75)
                    font.family: Ui.fontFamily
                    font.pixelSize: Ui.fontS
                    font.bold: true
                  }
                }
              }

              Loader {
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: parent.bottom
                height: trackSlot.rowHeight
                active: trackSlot.dragging
                  || (!trackSlot.hiddenItem && trackSlot.nearViewport)

                sourceComponent: TrackRow {
                  controller: root.controller
                  siblings: sectionCol.visibleSortedTracks
                  modelData: trackSlot.modelData
                  index: trackSlot.index
                  reorderColumn: sectionCol.reorderable ? playlistReorder : null
                  playlistId: root.detailKind === "playlist"
                    && root.detailInfo.editable === true
                    ? String(root.detailItem?.id ?? "") : ""
                  reorderIndex: sectionCol.reorderable
                    ? sectionCol.visibleSortedTracks.indexOf(trackSlot.modelData)
                    : -1
                  detailsMode: true
                  columns: sectionCol.trackColumns
                  sortedActive: sectionCol.sortColumn !== ""
                  freezeNumber: root.detailKind === "artist"
                  originalIndex: sectionCol.sectionTracks.indexOf(trackSlot.modelData)
                  selected: sectionCol.selectedRow === trackSlot.index
                  onSelectRequested: rowIndex => sectionCol.selectedRow = rowIndex
                }
              }
            }
          }
        }

        BrowseMoreCard {
          parent: cardFlow
          controller: root.controller
          target: sectionCol.sectionCards.length > 0
            ? (sectionCol.modelData.more ?? null) : null
          sectionTitle: heading.title
          shelfHidden: sectionCol.allHidden
        }
      }
    }

    // Dummy empty list: in-flow placeholder where the track
    // sections would render — an empty playlist reads as an
    // empty list here, and the suggestions below keep their
    // place instead of sitting under a page-centered overlay.
    Item {
      visible: root.controller !== null && !root.controller.detailLoading
        && root.controller.detail !== null
        && root.controller.detailSections.length === 0
      width: parent.width
      height: 156

      EmptyState {
        anchors.centerIn: parent
        iconName: "music"
        text: "Nothing here yet"
      }
    }

    // Owned-playlist suggestions: a refreshable batch under
    // the tracks; each row's + appends it to the open playlist in
    // place and drops the row (its delegate collapses).
    Column {
      visible: root.detailKind === "playlist"
        && root.detailInfo.editable === true
      width: parent.width
      spacing: Ui.m

      Row {
        spacing: Ui.m

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: "Suggestions"
          color: Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: 24
          font.bold: true
        }
        IconButton {
          objectName: "suggestionsRefreshButton"

          anchors.verticalCenter: parent.verticalCenter
          name: "update"
          iconSpinning: root.controller !== null
            && root.controller.suggestionsLoading
          slotSize: 32
          iconSize: 16
          flat: true
          tipText: "Refresh suggestions"
          tipSide: "bottom"
          actionable: root.controller !== null
            && !root.controller.suggestionsLoading
          onClicked: if (root.controller !== null)
            root.controller.refreshSuggestions()
        }
      }

      Column {
        width: parent.width
        spacing: 0

        Repeater {
          model: root.controller !== null
            ? root.controller.suggestionsItems : []

          delegate: Item {
            id: suggestionRow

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
              && root.controller.isItemHidden(suggestionRow.modelData)

            width: parent ? parent.width : 0
            height: suggestionRow.hiddenItem ? 0 : 52
            visible: !suggestionRow.hiddenItem || suggestionRow.height > 0.5
            clip: true
            opacity: suggestionRow.hiddenItem ? 0 : 1

            Behavior on height {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }
            Behavior on opacity {
              enabled: MotionPolicy.enabled
              NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
            }

            Component.onCompleted: _ensureArt()
            onModelDataChanged: _ensureArt()
            Component.onDestruction: {
              if (_artUrl !== "" && root.controller !== null)
                root.controller.releaseArtworkDemand(_artUrl, 80)
            }

            Rectangle {
              anchors.fill: parent
              color: suggestionHover.hovered
                ? Ui.tint("foreground_1", 0.07) : "transparent"
            }
            Rectangle {
              anchors.left: parent.left
              anchors.leftMargin: 8
              anchors.verticalCenter: parent.verticalCenter
              width: 40
              height: 40
              radius: RoundingPolicy.radius
              color: Ui.solid("background_2")
              clip: true

              Image {
                anchors.fill: parent
                asynchronous: true
                cache: true
                fillMode: Image.PreserveAspectCrop
                onStatusChanged: if (status === Image.Error
                    && root.controller !== null)
                  root.controller.invalidateArtwork(
                    String(suggestionRow.modelData.artworkUrl ?? ""), 80)
                source: root.controller !== null
                  ? root.controller.artworkSourceForUrl(
                      String(suggestionRow.modelData.artworkUrl ?? ""), 80) : ""
              }
              Icon {
                anchors.centerIn: parent
                visible: suggestionRow.modelData.artworkUrl === undefined
                  || String(suggestionRow.modelData.artworkUrl ?? "") === ""
                name: "music-track"
                size: 16
                colorKey: "foreground_1"
                opacity: 0.5
              }
            }
            Column {
              anchors.left: parent.left
              anchors.leftMargin: 48 + 12
              anchors.right: parent.right
              anchors.rightMargin: 48
              anchors.verticalCenter: parent.verticalCenter
              spacing: 1

              Text {
                width: parent.width
                text: String(suggestionRow.modelData.title ?? "")
                color: Ui.solid("foreground_0")
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontM
                font.bold: true
                elide: Text.ElideRight
                maximumLineCount: 1
              }
              Text {
                width: parent.width
                visible: String(suggestionRow.modelData.artist ?? "") !== ""
                text: String(suggestionRow.modelData.artist ?? "")
                color: Ui.tint("foreground_1", 0.55)
                font.family: Ui.fontFamily
                font.pixelSize: Ui.fontS
                elide: Text.ElideRight
                maximumLineCount: 1
              }
            }
            IconButton {
              objectName: "suggestionAddButton"

              anchors.right: parent.right
              anchors.rightMargin: 8
              anchors.verticalCenter: parent.verticalCenter
              name: "plus"
              slotSize: 32
              iconSize: 16
              flat: true
              tipText: "Add to playlist"
              tipSide: "bottom"
              actionable: root.controller !== null
                && !root.controller.librarySaveBusy
              onClicked: if (root.controller !== null)
                root.controller.addSuggestion(suggestionRow.modelData)
            }
            HoverHandler {
              id: suggestionHover
              enabled: !VbContext.contextMenu.hoverBlocked
            }
          }
        }
      }
    }

    Button {
      focusRing: false
      id: detailMoreButton

      width: implicitWidth
      label: "Load more"
      visible: root.controller !== null && !root.controller.detailLoading
        && !root.controller.detailAppending
        && root.controller.detailContinuation !== ""
      onClicked: if (root.controller !== null) root.controller.loadMoreDetail()
    }
    }
  }

  // Owned-playlist editor, opened from the header Edit button:
  // the file-manager dialog treatment, over the whole page.
  EditPlaylistPopup {
    id: editPopup

    anchors.fill: parent
    z: 20
    controller: root.controller
  }

  StickyPageTitle {
    id: stickyTitle

    anchors.fill: flick
    z: 5
    flickable: flick
    sourceSlot: root.bannerActive ? bannerTitleSlot : flowTitleSlot
    // Each term is an observable offset in the slot's content-space chain.
    sourceX: detailColumn.x + detailHeader.x + (root.bannerActive
      ? artistBanner.x + bannerTitleSlot.x
      : collectionHeader.x + collectionMeta.x + flowTitleSlot.x)
    sourceY: detailColumn.y + detailHeader.y + (root.bannerActive
      ? artistBanner.y + bannerTitleSlot.y
      : collectionHeader.y + collectionMeta.y + flowTitleSlot.y)
    title: root.controller !== null ? root.controller.detailTitle : ""
    titleSize: root.bannerActive ? 56 : Math.round(40 * root.coverScale)
    // Transform anchored to the buttons divider: progress starts
    // when that line reaches the pinned bar's bottom edge.
    anchorY: root.bannerActive
      ? detailColumn.y + detailHeader.y + artistBanner.y
        + bannerTitleSlot.y + bannerButtonsDivider.y
      : detailColumn.y + detailHeader.y + collectionHeader.y
        + collectionMeta.y + buttonsDivider.y
    listenersText: root.detailKind === "artist" ? root.monthlyListenersText : ""
  }

  ScrollBar {
    id: trackScrollBar

    flickable: flick
    anchors.right: parent.right
    anchors.rightMargin: 1
    anchors.top: parent.top
    anchors.topMargin: 8
    anchors.bottom: parent.bottom
    anchors.bottomMargin: 8
    thickness: 3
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
