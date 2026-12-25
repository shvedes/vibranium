pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0
import Vibranium.Common.Music 1.0

// One track row, in the MPD player's row vocabulary: index or
// current marker, artwork, title/artist, album on wide rows,
// duration, and queue actions. Used directly as a ListView
// delegate (modelData/index injected by the view) and nested by
// the search delegate (modelData/index handed in explicitly).
//
// In queue mode modelData is a queue entry {entryId, track};
// otherwise it is the track object itself.
Item {
  id: root

  required property var modelData
  // Defaulted rather than required: views inject the real index
  // into delegates, and a declared type must construct bare.
  property int index: 0
  property var adapter: null
  // Compatibility name for hosts written against a concrete
  // controller property; new hosts bind `adapter`.
  property alias controller: root.adapter
  property var siblings: []
  property bool queueMode: false
  // Host gate for preview surfaces (the queue panel's hover peek):
  // false makes the row inert — no hover reactions, no clicks, no
  // link hovers — even though HoverHandlers still track the pointer.
  property bool interactionsEnabled: true
  // Downloads list: the trailing hover lane (like/plus/download)
  // is replaced by the host's delete affordance.
  property bool downloadsMode: false
  // Optional muted sub-line under the title in details mode
  // (the downloads list shows the ~/shortened file path there).
  property string detailSubText: ""
  // Episode rows on their own show page: line 2 is the date only
  // (the show is the page framing); elsewhere it is
  // "<date> • <podcast>".
  property bool onShowPage: false
  // Details mode (Detail/Liked/Library track lists): columnar
  // layout aligned to the page header, single-click selection,
  // double-click play, hover play button in the number slot.
  property bool detailsMode: false
  // Column visibility is derived, not patched per page: in details
  // mode the row computes the shared column set from its siblings
  // (controller.trackColumns) - a column exists iff some track in
  // the list carries that fact. No show/hide flags to wire up.
  // Selection is owned by the hosting list (one row per list);
  // this row only renders it and requests changes.
  property bool selected: false
  signal selectRequested(int rowIndex)
  // Host interaction shape for local-library rows: YT surfaces keep
  // the defaults (single-click activation, no add/more lane); local
  // hosts opt into double-click play, the hover play button and the
  // trailing add-to-queue / more-actions buttons, and receive the
  // menu and queue intents through the signals below when their
  // adapter has no itemMenuRequested/addToQueue surface.
  property bool singleClickActivates: true
  property bool doubleClickActivates: false
  property bool hoverPlayButton: false
  property bool showAddToQueueButton: false
  property bool showMoreButton: false
  signal activateRequested(var track)
  signal menuRequested(var item, Item anchor, real x, real y)
  signal addToQueueRequested(var track)
  // Numbering context, owned by the hosting list: a non-default
  // sort renumbers by display position, except frozen lists
  // (artist Top tracks) whose stored rank/original position never
  // changes with sort. originalIndex is the item's loaded-order
  // index in its source list.
  property bool sortedActive: false
  property bool freezeNumber: false
  property int originalIndex: -1
  readonly property int storedNumber: root.track !== null
      && root.track.rank !== undefined && root.track.rank !== null
      && Number(root.track.rank) > 0 ? Number(root.track.rank)
      : (root.detailsMode && root.track !== null
        && root.track.trackNumber !== undefined
        && root.track.trackNumber !== null
        && Number(root.track.trackNumber) > 0
        ? Number(root.track.trackNumber) : -1)
  readonly property string numberText: {
    if (root.detailsMode && root.freezeNumber)
      return String(root.storedNumber > 0 ? root.storedNumber
        : (root.originalIndex >= 0 ? root.originalIndex + 1
          : (root.queueMode ? root.queueIndex : root.index) + 1))
    if (root.detailsMode && root.sortedActive) return String(root.index + 1)
    return String(root.storedNumber > 0 ? root.storedNumber
      : (root.queueMode ? root.queueIndex : root.index) + 1)
  }
  readonly property var numberTextItem: numText
  readonly property var streamsTextItem: streamsText
  readonly property var durationTextItem: durationText
  // The API label verbatim when it sends one ("47M plays" - it
  // never sends a raw count; the numeric `plays` is reconstructed
  // from that same shortened label, so showing it would fabricate
  // precision). Raw integer only when no label rides the item.
  readonly property string playsTextDisplay: {
    if (root.track === null) return ""
    const verbatim = root.track.playsText !== undefined
      && root.track.playsText !== null
      ? String(root.track.playsText) : ""
    if (verbatim !== "") return verbatim
    const plays = Number(root.track.plays ?? 0) || 0
    return plays > 0 ? String(Math.round(plays)) : ""
  }

  // Host-provided column set (computed once per list by its owner);
  // rows without a host derive from siblings as the fallback. The
  // per-row derivation is O(list) per row - hosts on big lists must
  // pass `columns` instead (see BrowseTrackList).
  property var columns: null
  // Host-owned playlist id (DetailPage pass-through): rows in an
  // editable owned playlist swap the dislike thumb for a
  // Remove-from-playlist hover button in the same lane slot.
  property string playlistId: ""
  readonly property bool _canRemoveFromPlaylist: root.playlistId !== ""
    && root.track !== null
    && String(root.track.setVideoId ?? "") !== ""
    && root.adapter !== null
    && typeof root.adapter.hasItemAction === "function"
    && root.adapter.hasItemAction(root.track, "removeFromPlaylist")
  readonly property var _columns: root.columns !== null ? root.columns
    : (root.detailsMode && root.adapter !== null
      && typeof root.adapter.trackColumns === "function"
      ? root.adapter.trackColumns(root.siblings, root.width)
      : ({ album: false, year: false, streams: false, duration: true }))
  // Queue title marquee: same profile as the cards (hold, ease
  // in, linear middle at 35px/s, ease out, hold, back), on hover
  // or on the current entry.
  readonly property real _badgesWidth:
    (explicitBadge.visible ? explicitBadge.implicitWidth + Ui.s / 2 : 0)
    + (videoBadge.visible ? videoBadge.implicitWidth + Ui.s / 2 : 0)
  readonly property real _titleAvail: titleColumn.width - root._badgesWidth
  readonly property real _titleOverflow: root.queueMode
    ? Math.max(0, titleText.implicitWidth - _titleAvail) : 0
  readonly property real _titleEasePx: _titleOverflow * 0.15
  readonly property real _titleMidPx: _titleOverflow * 0.7
  readonly property int _titleEaseMs: MotionPolicy.scaled(
    Math.max(30, Math.round(2 * _titleEasePx / 0.035)))
  readonly property int _titleMidMs: MotionPolicy.scaled(
    Math.max(30, Math.round(_titleMidPx / 0.035)))
  readonly property bool itemLiked: root.adapter !== null
    && typeof root.adapter.trackLiked === "function"
    ? root.adapter.trackLiked(root.track)
    : (root.track !== null && root.track.liked === true)
  readonly property bool itemDisliked: root.adapter !== null
    && typeof root.adapter.trackDisliked === "function"
    ? root.adapter.trackDisliked(root.track)
    : (root.track !== null && root.track.disliked === true)
  readonly property bool isEpisode: root.track !== null
    && (String(root.track.itemType ?? "") === "episode"
        || String(root.track.videoType ?? "") === "episode")
  readonly property real episodeProgress: root.track !== null
    ? (Number(root.track.progress ?? 0) || 0) : 0
  readonly property string episodeRemainingText: {
    const dur = root.track !== null
      ? (Number(root.track.durationSec ?? 0) || 0) : 0
    if (dur <= 0) return ""
    const mins = Math.max(1,
      Math.round(dur * (1 - root.episodeProgress / 100) / 60))
    return mins + (mins === 1 ? " min left" : " min left")
  }
  // Episode rows never render the stacked artist line: line 2
  // under the title already names the show ("<date> • <podcast>",
  // or just the date on the show's own page).
  readonly property bool episodeLayout: root.isEpisode && !root.queueMode
  readonly property bool episodeArtistDup: root.episodeLayout
  readonly property string episodeDateText: root.track !== null
    ? String(root.track.date ?? "") : ""
  readonly property string episodeShowText: root.track !== null
    ? String(root.track.podcast ?? "") : ""
  readonly property string episodeLine2: {
    if (!root.episodeLayout) return ""
    if (root.onShowPage) return root.episodeDateText
    if (root.episodeDateText !== "" && root.episodeShowText !== "")
      return root.episodeDateText + " • " + root.episodeShowText
    return root.episodeDateText !== "" ? root.episodeDateText
      : root.episodeShowText
  }
  readonly property bool episodePartial: root.episodeLayout
    && root.episodeProgress > 0 && root.episodeProgress < 100
  readonly property bool episodePlayed: root.episodeLayout
    && root.episodeProgress >= 100
  // Every episode row is this tall (title + line 2 + line 3), so
  // lists of mixed progress/description states never jitter.
  readonly property int episodeRowHeight: 84
  readonly property var episodeLine2Item: episodeSubText
  readonly property var episodeLine3Item: episodeLine3Loader.item
  readonly property var hoverPlayButtonItem: hoverPlayButton
  readonly property var currentMarkerItem: currentMarker
  readonly property var likedHeartItem: likedHeart
  readonly property var artistLineItem: artistLineLoader.item
  // The queue list's shared reorder engine (QueuePanel owns it,
  // mpd-player pattern); null outside the queue panel.
  property var reorderColumn: null
  // The row's index inside the reorder engine's row list when it
  // differs from the display index (owned playlists: the engine
  // rows are the visible tracks, hidden rows are collapsed out
  // of it). -1 = use the display index (the queue).
  property int reorderIndex: -1
  readonly property int _effectiveReorderIndex: root.reorderIndex >= 0
    ? root.reorderIndex : root.index
  readonly property var reorderHandleItem: reorderGripLoader.item
  // Displacement from the reorder engine for this row's model
  // slot, applied to the shift host below (the delegate itself
  // stays in its ListView slot, exactly as mpd's PanelQueueRow).
  readonly property real _reorderDisp: {
    const col = root.reorderColumn
    if (col === null || col === undefined) return 0
    const i = root._effectiveReorderIndex
    return col._rowY(i) - i * col.unit
  }

  // Raw local songs (MPD rows) normalize through the adapter's
  // toTrack when present, so one row shape serves both libraries;
  // already-normalized tracks (they carry `song`) pass through.
  readonly property var track: {
    if (root.queueMode)
      return root.modelData !== null && root.modelData !== undefined
        ? (root.modelData.track ?? null) : null
    const md = root.modelData ?? null
    if (md !== null && root.adapter !== null
        && typeof root.adapter.toTrack === "function"
        && md.song === undefined && md.file !== undefined)
      return root.adapter.toTrack(md)
    return md
  }
  readonly property string entryId: root.queueMode && root.modelData
    ? String(root.modelData.entryId ?? "") : ""
  // The menu item for this row: queue rows carry their entry marker
  // so the menu can drop queue-mutating entries that duplicate the
  // entry's presence (Add to queue).
  readonly property var menuTrack: root.queueMode && root.track !== null
    ? Object.assign({}, root.track, { _queueEntryId: root.entryId })
    : root.track
  readonly property int queueIndex: root.queueMode && root.modelData
    ? Number(root.modelData.queueIndex ?? -1) : -1
  // Downloaded/local equivalence for the trailing slot: browse
  // annotations carry `downloaded`, the local library carries
  // `local`, and every row in the downloads list is downloaded by
  // definition - none of them may offer a download button again.
  readonly property bool downloaded: root.downloadsMode
    || (root.adapter !== null && root.track !== null
      && typeof root.adapter.isTrackDownloaded === "function"
      ? root.adapter.isTrackDownloaded(root.track)
      : (root.track !== null
        && (root.track.downloaded === true || root.track.local === true)))
  // The page already frames this artist (artist page, or an album
  // reached through one): the stacked artist line would only repeat it.
  readonly property bool artistRedundant: {
    const c = root.adapter
    if (c === null || root.track === null) return false
    const ctxId = String(c.contextArtistId ?? "")
    if (ctxId === "") return false
    if (String(root.track.artistId ?? "") === ctxId) return true
    // Duck-typed, not Array.isArray: delegates deliver nested lists as
    // QML sequences where Array.isArray reports false.
    const credits = root.track.artists
    const count = credits !== null && credits !== undefined
      && typeof credits.length === "number" ? credits.length : 0
    for (let i = 0; i < count; i++) {
      if (String(credits[i]?.id ?? "") === ctxId) return true
    }
    return false
  }
  readonly property bool explicitTrack: root.track !== null
    && root.track.explicit === true
  // Video badge: the backend's video classification only
  // (official/user videos, or a "video" itemType) — the same
  // facts the yt-music backend's hiddenBySongsOnly uses.
  // Independent of explicit: both badges may show together.
  readonly property bool videoTrack: root.track !== null
    && (String(root.track.videoType ?? "") === "officialVideo"
        || String(root.track.videoType ?? "") === "userVideo"
        || String(root.track.itemType ?? "") === "video")
  // "Songs only" (the yt-music adapter's setting fact): while
  // on, video rows are hidden on most pages and the video
  // badge is suppressed everywhere — album/playlist/library
  // rows stay, but unmarked. Adapters without the fact
  // (local libraries) count as off.
  readonly property bool songsOnly: root.adapter !== null
    && root.adapter !== undefined
    && root.adapter.songsOnlySetting === true
  readonly property bool unavailable: root.track !== null
    && root.track.playable === false
  readonly property string unavailableReasonText: root.track !== null
    && root.track.unavailableReason !== undefined
    && root.track.unavailableReason !== null
    && String(root.track.unavailableReason) !== ""
    ? String(root.track.unavailableReason) : "Unavailable"
  readonly property var shiftHostItem: shiftHost
  readonly property var rowAreaItem: rowArea
  readonly property var downloadBadgeItem: downloadedIndicator
  readonly property var downloadButtonItem: trackDownloadButton
  readonly property var explicitBadgeItem: explicitBadge
  readonly property var videoBadgeItem: videoBadge
  readonly property var titleTextItem: titleText
  readonly property var thumbArtItem: thumbArt
  readonly property var thumbFallbackItem: thumbFallback
  readonly property var thumbArtBoxItem: thumbArtBox
  readonly property var titleColumnItem: titleColumn
  // Download capability: YT Music exposes it per item, local
  // adapters as a plain bool (false hides the whole lane).
  readonly property bool downloadCapable: root.adapter !== null
    && (typeof root.adapter.canDownload === "function"
      || root.adapter.canDownload === true)
  readonly property bool canDownload: root.downloadCapable && root.adapter !== null
    && root.track !== null
    && (typeof root.adapter.canDownload === "function"
      ? root.adapter.canDownload(root.track) === true
      : root.adapter.canDownload === true)
  // In queue mode the current entry carries the same playback
  // error/busy surface as the playback bar, read from the shared
  // controller facts and intents (no second IPC path).
  // Errors only: transient busy phases (resolving/buffering/
  // seeking) carry no text message on queue entries.
  readonly property bool showQueueError: root.queueMode && root.isCurrent
    && root.adapter !== null
    && String(root.adapter.playbackErrorText ?? "") !== ""
  readonly property bool hovered: rowHover.hovered && root.interactionsEnabled
    && !VbContext.contextMenu.hoverBlocked
  // The row background composited over the panel ground: the
  // marquee edge shadows fade to exactly this, so no patch edge
  // shows against hover/current/zebra tints.
  readonly property color _rowBgSolid: root.detailsMode && root.selected
    ? Ui.mix("background_1", "accent", 0.20)
    : root.isCurrent ? Ui.mix("background_1", "accent", 0.16)
    : root.hovered ? Ui.mix("background_1", "foreground_1", 0.07)
    : (!root.queueMode && root.index % 2 === 0
      ? Ui.mix("background_1", "foreground_1", 0.045)
      : Ui.solid("background_1"))
  readonly property bool isCurrent: {
    const c = root.adapter
    if (c === null || root.track === null) return false
    if (root.queueMode) return root.entryId !== "" && c.currentEntryId === root.entryId
    const cur = c.currentTrack
    if (cur === null) return false
    const curId = String(cur.id ?? "")
    const rowId = String(root.track.id ?? "")
    if (curId !== "" && rowId !== "") return curId === rowId
    return String(cur.title ?? "") === String(root.track.title ?? "")
      && String(cur.artist ?? "") === String(root.track.artist ?? "")
  }

  implicitWidth: parent ? parent.width : 0
  implicitHeight: root.episodeLayout ? root.episodeRowHeight
    : root.showQueueError ? 80
    : (root.detailsMode && root.detailSubText !== "") ? 68 : 52
  opacity: !root.queueMode && root.adapter?.offline === true
    && root.track?.offline !== true ? 0.55 : 1

  Component.onCompleted: root._ensureArt()
  onModelDataChanged: root._ensureArt()
  onAdapterChanged: root._ensureArt()
  Component.onDestruction: {
    const a = root.adapter
    if (a !== null && a !== undefined && root._thumbKey !== ""
        && typeof a.releaseArtworkFor === "function")
      a.releaseArtworkFor(root._thumbKey, 80)
  }

  property string _thumbKey: ""
  property string _signalThumbUrl: ""

  // Displayed thumbnail: the signal-filled URL wins (caches that
  // fill silently); otherwise the adapter's binding-observable
  // cached read, which repaints when the cache publishes.
  readonly property string _thumbSource: root._signalThumbUrl !== ""
    ? root._signalThumbUrl
    : (root.adapter !== null && root.track !== null
      && typeof root.adapter.artworkFor === "function"
      ? String(root.adapter.artworkFor(root.track, 80)?.url ?? "") : "")

  function _ensureArt() {
    const a = root.adapter
    if (a === null || a === undefined || root.track === null
        || typeof a.artworkFor !== "function") return
    const r = a.artworkFor(root.track, 80)
    const k = r !== null && r !== undefined ? String(r.key ?? "") : ""
    if (k === root._thumbKey) return
    if (root._thumbKey !== "" && typeof a.releaseArtworkFor === "function")
      a.releaseArtworkFor(root._thumbKey, 80)
    root._thumbKey = k
    root._signalThumbUrl = ""
    if (k !== "" && typeof a.ensureArtworkFor === "function")
      a.ensureArtworkFor(root.track, 80)
  }

  Connections {
    target: root.adapter
    ignoreUnknownSignals: true

    function onArtworkReady(key, url) {
      if (key === root._thumbKey) root._signalThumbUrl = String(url ?? "")
    }
  }

  function _activate() {
    if (root.unavailable || root.track === null) return
    const a = root.adapter
    if (root.queueMode) {
      if (a !== null && a !== undefined
          && typeof a.playQueueEntry === "function")
        a.playQueueEntry(root.entryId)
      return
    }
    if (a !== null && a !== undefined
        && typeof a.activateItem === "function") {
      a.activateItem(root.track, root.siblings)
      return
    }
    if (a !== null && a !== undefined
        && typeof a.playSong === "function") {
      a.playSong(root.track.song ?? root.track)
      return
    }
    root.activateRequested(root.track)
  }

  // Details-mode play (double-click / hover play button): selects
  // the row and plays it, through the same activation path.
  function _playDetails() {
    if (root.unavailable) return
    root.selectRequested(root.index)
    root._activate()
  }

  function _fmtTime(sec) {
    const a = root.adapter
    if (a !== null && a !== undefined && typeof a.fmtTime === "function")
      return a.fmtTime(sec)
    const s = Math.max(0, Math.round(Number(sec) || 0))
    return Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0")
  }

  function _requestMenu(item, siblings, anchor, x, y) {
    const a = root.adapter
    if (a !== null && a !== undefined
        && typeof a.itemMenuRequested === "function")
      a.itemMenuRequested(item, siblings, anchor, x, y)
    else
      root.menuRequested(item, anchor, x, y)
  }

  HoverHandler {
    id: rowHover
  }

  // Shift host: displaced by the reorder engine while dragging.
  // Explicit x/y/size, NOT anchors.fill - an anchored item's y is
  // owned by the anchor, which silently ate the displacement and
  // killed live reordering.
  Item {
    id: shiftHost

    x: 0
    width: parent.width
    height: parent.height
    y: root._reorderDisp
    opacity: root.unavailable ? 0.55 : 1
    z: root.reorderColumn !== null && root.reorderColumn !== undefined
      && root.reorderColumn._from === root._effectiveReorderIndex ? 2 : 0

    Behavior on y {
      enabled: root.reorderColumn !== null
        && root.reorderColumn._rowShiftAnimated(root._effectiveReorderIndex)
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }

  Rectangle {
    anchors.fill: parent
    color: root.detailsMode && root.selected ? Ui.tint("accent", 0.20)
      : root.hovered ? Ui.tint("foreground_1", 0.07)
      // No zebra in the queue: displaced rows would merge same-
      // shaded neighbours into one block while rearranging.
      : (!root.queueMode && root.index % 2 === 0
        ? Ui.tint("foreground_1", 0.045) : "transparent")
  }
  // Active-entry accent: its own layer fading in/out as the
  // current entry moves between rows (base/hover/zebra above
  // stay instant; only this switch fades, per motion policy).
  Rectangle {
    objectName: "trackRowActiveBg"

    anchors.fill: parent
    color: Ui.tint("accent", 0.16)
    opacity: root.isCurrent
      && !(root.detailsMode && root.selected) ? 1 : 0
    Behavior on opacity {
      enabled: MotionPolicy.enabled
      NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
    }
  }

  // Cursor-anchored unavailable hint: the proxy follows the mouse
  // inside the row, so the bubble sits above the cursor (placement
  // re-evaluates from the anchor's live geometry) instead of above
  // the row's center.
  Item {
    id: tipAnchor

    width: 1
    height: 1
    x: rowArea.mouseX
    y: rowArea.mouseY
    visible: false
  }

  // Demand-loaded (see IconButton): an idle ToolTip per row made
  // every row re-evaluate anchor placement on scroll/resize.
  Loader {
    // qmllint disable missing-property
    active: (root.unavailable && root.hovered)
      || (item !== null && item !== undefined && item.opacity > 0)
    // qmllint enable missing-property

    sourceComponent: Component {
      ToolTip {
        anchorItem: tipAnchor
        text: root.unavailable ? root.unavailableReasonText : ""
        open: root.unavailable && root.hovered
        side: "top"
      }
    }
  }

  MouseArea {
    id: rowArea

    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    hoverEnabled: true
    enabled: root.interactionsEnabled
    cursorShape: root.unavailable ? Qt.ForbiddenCursor : Qt.ArrowCursor
    // Details lists: single click selects only (unavailable rows
    // are inert, as in every mode); double click plays. Every
    // other surface keeps the single-click activation.
    onClicked: mouse => {
      if (mouse.button === Qt.RightButton) {
        root._requestMenu(root.menuTrack, root.siblings, root, mouse.x, mouse.y)
        return
      }
      if (root.unavailable) return
      if (root.detailsMode && !root.queueMode)
        root.selectRequested(root.index)
      else if (root.singleClickActivates)
        root._activate()
    }
    onDoubleClicked: mouse => {
      if (mouse.button === Qt.LeftButton && !root.queueMode
          && (root.detailsMode || root.doubleClickActivates))
        root._playDetails()
    }
  }

  Row {
    anchors.fill: parent
    anchors.leftMargin: 8
    anchors.rightMargin: 8
    anchors.bottomMargin: root.showQueueError ? 28 : 0
    spacing: 12

    Item {
      anchors.verticalCenter: parent.verticalCenter
      width: 28
      height: 28

      Text {
        id: numText

        anchors.centerIn: parent
        visible: !root.isCurrent
          && !((root.detailsMode || root.hoverPlayButton) && root.hovered
            && !root.unavailable)
        // Ranked rows (charts) lead with the provider rank when
        // present; trend glyphs are not shipped, so number only.
        // Details rows renumber by display position under a sort
        // (see numberText); otherwise the stored number wins.
        text: root.numberText
        color: Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
      // Current-track marker: dummy animated bars (not audio-
      // reactive). They bounce only while actually playing and
      // freeze mid-height otherwise; deliberately NOT gated on
      // MotionPolicy, per design.
      Item {
        id: currentMarker

        anchors.centerIn: parent
        width: 18
        height: 18
        visible: root.isCurrent
        readonly property bool animating: root.adapter !== null
          && root.adapter.isPlaying

        // Bars only on the current row: 4 delegates + animations
        // per row for a marker one row in a hundred can show.
        Repeater {
          model: root.isCurrent ? 4 : 0

          delegate: Rectangle {
            id: bar

            required property int index

            x: bar.index * 5
            anchors.bottom: currentMarker.bottom
            width: 3
            radius: 1.5
            color: Ui.solid("accent")
            height: 6 + bar.index

            SequentialAnimation on height {
              running: currentMarker.animating
              loops: Animation.Infinite

              NumberAnimation {
                to: 10 + bar.index * 2
                duration: 300 + bar.index * 70
                easing.type: Easing.InOutQuad
              }
              NumberAnimation {
                to: 5
                duration: 260 + bar.index * 50
                easing.type: Easing.InOutQuad
              }
            }
          }
        }
      }
      // Hover play in the number slot (details lists only): the
      // current row keeps its marker instead, even when hovered.
      IconButton {
        id: hoverPlayButton

        anchors.verticalCenter: parent.verticalCenter
        // Fills the whole order space edge to edge — from the
        // row's left edge (the slot sits 8px in) across the slot
        // and its trailing gap to the artwork — at full entry
        // height, instead of a small centered square. Square
        // corners so the rectangle sits flush.
        x: -8
        width: parent.width + 20
        height: root.implicitHeight
        cornerRadius: 0
        // Fades like the trailing-lane buttons (download): the
        // base visibility stays, opacity rides hover, and the
        // button is inert while faded out.
        visible: (root.detailsMode || root.hoverPlayButton)
          && !root.isCurrent && !root.unavailable
        opacity: root.hovered ? 1 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        enabled: root.hovered
        name: "play"
        slotSize: 28
        iconSize: 14
        flat: true
        takesFocus: false
        colorKey: "accent"
        tipText: "Play"
        tipSide: "bottom"
        onClicked: root._playDetails()

        // Hover-only area on top of the button (no buttons accepted, so
        // presses still land on the button beneath).
        MouseArea {
          anchors.fill: parent
          hoverEnabled: true
          acceptedButtons: Qt.NoButton
          cursorShape: Qt.ArrowCursor
        }
      }
    }

    // Drag grip immediately after the number: queue rows always,
    // owned-playlist rows whenever the host wired a reorder
    // column (DetailPage, editable playlists only).
    Loader {
      id: reorderGripLoader

      anchors.verticalCenter: parent.verticalCenter
      active: root.queueMode || root.reorderColumn !== null
      visible: active

      sourceComponent: Component {
        ReorderHandle {
          // No bubble (mpd-player's choice): a tooltip per row fights
          // the drag and loops bindings in windowless surfaces.
          tipText: ""
          index: root._effectiveReorderIndex
          column: root.reorderColumn
        }
      }
    }

    Rectangle {
      id: thumbArtBox

      anchors.verticalCenter: parent.verticalCenter
      width: 40
      height: 40
      radius: RoundingPolicy.radius
      color: Ui.solid("background_2")
      clip: true

      Image {
        id: thumbArt

        anchors.fill: parent
        asynchronous: true
        cache: true
        onStatusChanged: if (status === Image.Error
            && root.adapter !== null && root.track !== null
            && root._thumbKey !== ""
            && typeof root.adapter.invalidateArtworkFor === "function")
          root.adapter.invalidateArtworkFor(root._thumbKey, 80)
        // Decode at the requested artwork edge (80, see _ensureArt)
        // instead of the thumbnail file's natural size.
        sourceSize.width: 80
        sourceSize.height: 80
        fillMode: Image.PreserveAspectCrop
        source: root._thumbSource
        opacity: thumbArt.status === Image.Ready ? 1 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }
      Icon {
        id: thumbFallback

        anchors.centerIn: parent
        visible: thumbArt.status !== Image.Ready
        name: "music-track"
        size: 16
        colorKey: "foreground_1"
        opacity: 0.5
      }
      // No hover remove button on the artwork: queue removal is
      // context-menu only (BrowseItemMenu's Remove from queue).
    }

    Column {
      id: titleColumn

      anchors.verticalCenter: parent.verticalCenter
      // Reserve only the trailing lane (row actions); the title's
      // own badges share the title line inside this width. In
      // details mode the width comes from the shared column
      // contract so the header's Title cell matches exactly.
      // Queue rows reserve exactly what precedes/follows the
      // title (margins 16 + number 28 + grip 16 + thumb 40 +
      // duration 48 + gaps, +28 when the downloaded mark shows):
      // the duration must hug the right edge, not trail dead
      // space after an over-reserved lane.
      width: root.detailsMode && root.adapter !== null
        && typeof root.adapter.detailsTitleWidth === "function"
        ? root.adapter.detailsTitleWidth(root.width, root._columns,
            !root.queueMode && root.reorderColumn !== null ? 28 : 0)
        : root.queueMode
          ? Math.max(60, root.width - 196
              - (root.downloaded ? 28 : 0))
          : Math.max(80, root.width - 330 - 40)
      spacing: 1

      // Left-packed title line: [E] [video] [title] hugging the
      // glyphs — the title takes only its implicit width (eliding
      // only when the badges leave it less), never the full column,
      // so both badges sit literally next to the rendered title.
      Row {
        width: Math.min(implicitWidth, parent.width)
        spacing: Ui.s / 2

        // Conventional explicit mark: a single E in a compact
        // bordered square, before the title. Pure indicator.
        Rectangle {
          id: explicitBadge

          anchors.verticalCenter: parent.verticalCenter
          visible: root.explicitTrack
          implicitWidth: explicitBadgeText.implicitWidth + 8
          implicitHeight: 17
          radius: RoundingPolicy.radius
          color: "transparent"
          border.width: 1
          border.color: Ui.tint("foreground_1", 0.45)

          Text {
            id: explicitBadgeText

            anchors.centerIn: parent
            text: "E"
            color: Ui.tint("foreground_1", 0.65)
            font.family: Ui.fontFamily
            font.pixelSize: Ui.fontXs
            font.bold: true
            textFormat: Text.PlainText
          }
          HoverHandler {
            id: explicitBadgeHover
            enabled: explicitBadge.visible && root.interactionsEnabled
              && !VbContext.contextMenu.hoverBlocked
          }
          // Demand-loaded like the downloaded mark's hint: an
          // idle ToolTip per badge per row would re-evaluate
          // placement on every scroll/resize.
          Loader {
            // qmllint disable missing-property
            active: (explicitBadgeHover.hovered && root.interactionsEnabled)
              || (item !== null && item !== undefined && item.opacity > 0)
            // qmllint enable missing-property

            sourceComponent: Component {
              ToolTip {
                anchorItem: explicitBadge
                text: "Explicit"
                open: explicitBadgeHover.hovered && root.interactionsEnabled
                side: "top"
              }
            }
          }
        }
        // Video mark: the recording glyph in the same compact
        // bordered square as the explicit badge, right beside
        // it. Pure indicator; independent of explicit, so both
        // badges can be visible at the same time.
        Rectangle {
          id: videoBadge

          anchors.verticalCenter: parent.verticalCenter
          visible: root.videoTrack && !root.songsOnly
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
            id: videoBadgeHover
            enabled: videoBadge.visible && root.interactionsEnabled
              && !VbContext.contextMenu.hoverBlocked
          }
          Loader {
            // qmllint disable missing-property
            active: (videoBadgeHover.hovered && root.interactionsEnabled)
              || (item !== null && item !== undefined && item.opacity > 0)
            // qmllint enable missing-property

            sourceComponent: Component {
              ToolTip {
                anchorItem: videoBadge
                text: "Video"
                open: videoBadgeHover.hovered && root.interactionsEnabled
                side: "top"
              }
            }
          }
        }
        // Title lane: clipped wrapper so the queue marquee
        // scrolls the text inside its own lane (right of the
        // badge), never across it.
        Item {
          anchors.verticalCenter: parent.verticalCenter
          width: root.queueMode
            ? parent.parent.width - root._badgesWidth
            : Math.max(24, Math.min(titleText.implicitWidth,
              parent.parent.width - root._badgesWidth))
          height: titleText.implicitHeight
          clip: root.queueMode

          Text {
          id: titleText

          anchors.verticalCenter: parent.verticalCenter
          width: root.queueMode ? implicitWidth : parent.width
          text: root.track ? String(root.track.title ?? "") : ""
          color: root.unavailable ? Ui.tint("foreground_1", 0.45)
            : root.isCurrent ? Ui.solid("accent") : Ui.solid("foreground_0")
          font.family: Ui.fontFamily
          font.pixelSize: Ui.fontM
          font.bold: root.isCurrent
          elide: root.queueMode ? Text.ElideNone : Text.ElideRight
          maximumLineCount: 1

          SequentialAnimation on x {
            id: titleMarquee

            running: root.queueMode && root._titleOverflow > 0.5
              && MotionPolicy.enabled && (root.hovered || root.isCurrent)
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
              to: -root._titleOverflow
              duration: root._titleEaseMs
              easing.type: Easing.OutQuad
            }
            PauseAnimation { duration: MotionPolicy.scaled(300) }
            NumberAnimation {
              to: -root._titleOverflow + root._titleEasePx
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

            target: titleText
            property: "x"
            to: 0
            easing.type: Easing.OutCubic
          }
          Connections {
            target: root

            function onHoveredChanged() {
              if (!root.hovered && !root.isCurrent) {
                titleMarquee.stop()
                titleReturn.duration = Math.max(1,
                  Math.round(Math.abs(titleText.x) / 0.035))
                titleReturn.start()
              }
            }
          }
        }
          // Marquee edge shadows (the player panel title lane):
          // each side fades in exactly while text is cut off there.
          Rectangle {
            anchors.left: parent.left
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 40
            visible: root.queueMode
            opacity: Math.min(1, Math.max(0, -titleText.x) / 40)
            gradient: Gradient {
              orientation: Gradient.Horizontal
              GradientStop { position: 0; color: root._rowBgSolid }
              GradientStop { position: 0.5
                ; color: Ui.alpha(root._rowBgSolid, 0.45) }
              GradientStop { position: 1
                ; color: Ui.alpha(root._rowBgSolid, 0) }
            }
          }
          Rectangle {
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            width: 40
            visible: root.queueMode
            opacity: Math.min(1,
              Math.max(0, root._titleOverflow + titleText.x) / 40)
            gradient: Gradient {
              orientation: Gradient.Horizontal
              GradientStop { position: 0
                ; color: Ui.alpha(root._rowBgSolid, 0) }
              GradientStop { position: 0.5
                ; color: Ui.alpha(root._rowBgSolid, 0.45) }
              GradientStop { position: 1; color: root._rowBgSolid }
            }
          }
        }
      }
      // Stacked artist line, player-panel style in every mode:
      // title over per-artist segments (never a separate column).
      // Loader-gated like the episode line: on artist pages every
      // row is redundant here, and building segment hover/click
      // subtrees for invisible rows taxed long lists for nothing.
      Loader {
        id: artistLineLoader

        width: parent.width
        // qmllint disable missing-property
        height: item !== null && item !== undefined ? item.implicitHeight : 0
        // qmllint enable missing-property
        active: !root.artistRedundant && !root.episodeArtistDup

        sourceComponent: Component {
          ArtistLine {
            width: parent.width
            adapter: root.adapter
            track: root.track
            interactive: root.interactionsEnabled && !root.unavailable
            marqueeOnHover: root.queueMode
            marqueeActive: root.isCurrent
            shadowColor: root._rowBgSolid
            dimmed: root.unavailable
            onContextRequested: function(segment, anchor, x, y) {
              root._requestMenu({
                kind: "artist", id: String(segment.id ?? ""),
                title: String(segment.name ?? ""),
                channelId: String(segment.id ?? ""),
                actions: ["open", "copyLink"] }, [], anchor, x, y)
            }
          }
        }
      }
      Text {
        width: parent.width
        visible: root.detailsMode && root.detailSubText !== ""
          && !root.episodeLayout
        text: root.detailSubText
        color: Ui.tint("foreground_1", 0.45)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
        maximumLineCount: 1
      }
      // Episode line 2: "<date> • <podcast>" on the show's own
      // page just the date. The artist line above is suppressed
      // for episodes so the show is never named twice.
      Text {
        id: episodeSubText

        objectName: "episodeLine2Text"
        width: parent.width
        visible: root.episodeLayout
        text: root.episodeLine2
        color: Ui.tint("foreground_1", 0.45)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        elide: Text.ElideRight
        maximumLineCount: 1
      }
      // Episode line 3, inside the text column (never a
      // full-row-width strip between rows): partial progress is
      // a 3px bar followed by the remaining-time label, played
      // reads "Played", otherwise a one-line description snippet.
      // Loader-gated to episode rows only, so ordinary rows in
      // huge lists pay nothing for the episode subtree.
      Loader {
        id: episodeLine3Loader

        objectName: "episodeLine3"
        width: parent.width
        height: root.episodeLayout ? 16 : 0
        visible: root.episodeLayout
        active: root.episodeLayout
        sourceComponent: Component { EpisodeLine3Content {} }
      }

    }

    Item {
      id: albumClip

      anchors.verticalCenter: parent.verticalCenter
      width: root.detailsMode
        ? Number(root.adapter?.detailsAlbumW ?? 150)
        : 150
      height: albumText.implicitHeight
      visible: root.detailsMode ? root._columns.album === true
        : (root.width > 900 && root.track !== null
          && String(root.track.album ?? "") !== "")
      clip: true

      // Long album names scroll inside the clipped column on hover,
      // with the shared card marquee profile (hold, ease in, linear
      // middle at 35px/s, ease out, hold, back).
      Text {
        id: albumText

        readonly property bool albumLinkable: root.adapter !== null
          && !root.unavailable && root.track !== null
          && String(root.track.albumId ?? "") !== ""
        readonly property real overflow: Math.max(0,
          implicitWidth - albumClip.width)
        readonly property real _easePx: overflow * 0.15
        readonly property real _midPx: overflow * 0.7
        readonly property int _easeMs: MotionPolicy.scaled(
          Math.max(30, Math.round(2 * _easePx / 0.035)))
        readonly property int _midMs: MotionPolicy.scaled(
          Math.max(30, Math.round(_midPx / 0.035)))
        readonly property bool _linkHot: albumLinkable
          && root.interactionsEnabled && albumHover.hovered

        x: 0
        width: implicitWidth
        text: root.track ? String(root.track.album ?? "") : ""
        // Album link, same treatment as the artist line: accent +
        // underline on hover, click opens the album (kind derived
        // from the id shape). Inert without an album id or when the
        // row itself is unavailable.
        color: _linkHot ? Ui.solid("accent")
          : root.unavailable ? Ui.tint("foreground_1", 0.35)
          : Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        font.underline: _linkHot
        maximumLineCount: 1

        SequentialAnimation {
          id: albumMarquee

          running: root.interactionsEnabled && albumHover.hovered
            && albumText.overflow > 0.5 && MotionPolicy.enabled
          loops: Animation.Infinite

          PauseAnimation { duration: MotionPolicy.scaled(300) }
          NumberAnimation {
            target: albumText
            property: "x"
            to: -albumText._easePx
            duration: albumText._easeMs
            easing.type: Easing.InQuad
          }
          NumberAnimation {
            target: albumText
            property: "x"
            to: -(albumText._easePx + albumText._midPx)
            duration: albumText._midMs
            easing.type: Easing.Linear
          }
          NumberAnimation {
            target: albumText
            property: "x"
            to: -albumText.overflow
            duration: albumText._easeMs
            easing.type: Easing.OutQuad
          }
          PauseAnimation { duration: MotionPolicy.scaled(300) }
          NumberAnimation {
            target: albumText
            property: "x"
            to: -albumText.overflow + albumText._easePx
            duration: albumText._easeMs
            easing.type: Easing.InQuad
          }
          NumberAnimation {
            target: albumText
            property: "x"
            to: -albumText._easePx
            duration: albumText._midMs
            easing.type: Easing.Linear
          }
          NumberAnimation {
            target: albumText
            property: "x"
            to: 0
            duration: albumText._easeMs
            easing.type: Easing.OutQuad
          }
        }
        NumberAnimation {
          id: albumReturn

          target: albumText
          property: "x"
          to: 0
          easing.type: Easing.OutCubic
        }
        onOverflowChanged: {
          if (overflow <= 0.5) {
            albumMarquee.stop()
            albumReturn.stop()
            albumText.x = 0
          }
        }
      }

      HoverHandler {
        id: albumHover

        enabled: root.interactionsEnabled
          && !VbContext.contextMenu.hoverBlocked
        cursorShape: albumText.albumLinkable
          ? Qt.PointingHandCursor : Qt.ArrowCursor
        onHoveredChanged: {
          if (hovered) {
            albumReturn.stop()
          } else {
            albumMarquee.stop()
            albumReturn.duration = Math.max(1,
              Math.round(Math.abs(albumText.x) / 0.035))
            albumReturn.start()
          }
        }
      }
      MouseArea {
        anchors.fill: parent
        enabled: albumText.albumLinkable
        cursorShape: Qt.PointingHandCursor
        onClicked: {
          const albumId = String(root.track.albumId ?? "")
          const kind = albumId.startsWith("MPRE") ? "album"
            : albumId.startsWith("VL") ? "playlist"
            : albumId.startsWith("UC") ? "artist" : ""
          if (kind !== "" && root.adapter !== null
              && typeof root.adapter.openItem === "function")
            root.adapter.openItem({ kind: kind, id: albumId,
              title: String(root.track.album ?? "") })
          else if (root.adapter !== null && root.track !== null
              && String(root.track.album ?? "") !== ""
              && typeof root.adapter.openAlbum === "function")
            root.adapter.openAlbum(String(root.track.album))
        }
      }
    }

    // Details Year column: present only when the list carries
    // years (see _columns); empty for individual rows without one.
    Text {
      id: yearText

      anchors.verticalCenter: parent.verticalCenter
      width: Number(root.adapter?.detailsYearW ?? 52)
      visible: root.detailsMode && root._columns.year === true
      text: root.track !== null && root.track.year !== undefined
        && root.track.year !== null ? String(root.track.year) : ""
      color: Ui.tint("foreground_1", 0.5)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      elide: Text.ElideRight
      maximumLineCount: 1
    }

    // Details Streams column: playsText verbatim, else the
    // compact count, else empty. Shown only when the list carries
    // play counts (_columns), under the same responsive rule.
    Text {
      id: streamsText

      anchors.verticalCenter: parent.verticalCenter
      width: Number(root.adapter?.detailsStreamsW ?? 84)
      visible: root.detailsMode && root._columns.streams === true
      text: root.detailsMode ? root.playsTextDisplay : ""
      color: Ui.tint("foreground_1", 0.5)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      elide: Text.ElideRight
      maximumLineCount: 1
    }

    // Duration cell: the duration alone (episode progress and
    // its remaining-time/Played label live on line 3 of the text
    // column, so every episode row keeps one height).
    Column {
      anchors.verticalCenter: parent.verticalCenter
      visible: root.detailsMode ? root._columns.duration === true : true
      width: root.detailsMode ? 64 : 48
      spacing: 2

      Text {
        id: durationText

        width: parent.width
        horizontalAlignment: Text.AlignRight
        text: root.track !== null
          ? (Number(root.track.durationSec ?? 0) > 0
              ? root._fmtTime(Number(root.track.durationSec)) : "") : ""
        color: Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
      }
    }

    // Hover dislike toggle, beside the like heart:
    // filled red when disliked, outline otherwise; details only.
    // In an owned playlist (host playlistId + the remove action)
    // this slot is Remove from playlist instead.
    IconButton {
      id: dislikedThumb

      objectName: root._canRemoveFromPlaylist
        ? "trackRowRemoveFromPlaylistButton" : "trackRowDislikeButton"
      anchors.verticalCenter: parent.verticalCenter
      visible: root.detailsMode && !root.queueMode && !root.downloadsMode
        && !root.unavailable
        && (root._canRemoveFromPlaylist || root.adapter?.canDislike === true)
      opacity: root._canRemoveFromPlaylist
        ? (root.hovered ? 1 : 0)
        : (root.hovered || root.itemDisliked) ? 1 : 0
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
      enabled: root.adapter !== null && root.track !== null
      actionable: root._canRemoveFromPlaylist
        ? (root.hovered && root.adapter?.librarySaveBusy !== true)
        : ((root.hovered || root.itemDisliked)
          && root.adapter?.accountWrites === true
          && root.track !== null
          && String(root.track.id ?? "") !== "")
      name: root._canRemoveFromPlaylist ? "clear" : "thumbs-down"
      slotSize: 28
      iconSize: 14
      flat: true
      colorKey: root._canRemoveFromPlaylist ? "red"
        : root.itemDisliked ? "red" : "foreground_1"
      hoverColorKey: root._canRemoveFromPlaylist ? "red"
        : root.itemDisliked ? "red" : "accent"
      takesFocus: false
      tipText: root._canRemoveFromPlaylist ? "Remove from playlist"
        : root.itemDisliked ? "Remove dislike" : "Dislike"
      disabledTip: root.adapter !== null
        && root.adapter.accountWrites !== true
        ? String(root.adapter.signInRequiredReason ?? "") : ""
      tipSide: "bottom"
      onClicked: if (root.adapter !== null && root.track !== null) {
        if (root._canRemoveFromPlaylist) {
          if (typeof root.adapter.removeTrackFromPlaylist === "function")
            root.adapter.removeTrackFromPlaylist(root.playlistId, root.track)
        } else if (typeof root.adapter.setDisliked === "function")
          root.adapter.setDisliked(String(root.track.id ?? ""), !root.itemDisliked)
      }
    }
    // Hover like toggle, in the same trailing lane as Add-to-queue
    // and Download: filled red when liked, outline otherwise.
    // Details lists only (the permanent Liked column is gone).
    IconButton {
      id: likedHeart
      objectName: "trackRowLikeButton"

      anchors.verticalCenter: parent.verticalCenter
      visible: root.detailsMode && !root.queueMode && !root.downloadsMode
        && !root.unavailable && root.adapter?.canLike === true
      // Liked tracks keep their filled heart on show; unliked
      // outlines join only on hover, like the neighbouring actions.
      // Signed out the hovered heart stays greyed and its tip says
      // why the click is refused.
      opacity: (root.hovered || root.itemLiked)
        ? (root.adapter !== null && root.adapter.accountWrites !== true
            ? Ui.disabledOpacity : 1) : 0
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
      enabled: root.adapter !== null && root.track !== null
      actionable: (root.hovered || root.itemLiked)
        && root.adapter?.accountWrites === true
        && root.track !== null
        && String(root.track.id ?? "") !== ""
      name: root.itemLiked ? "heart-filled" : "heart"
      slotSize: 28
      iconSize: 14
      flat: true
      colorKey: root.itemLiked ? "red" : "foreground_1"
      hoverColorKey: root.itemLiked ? "red" : "accent"
      takesFocus: false
      tipText: root.itemLiked ? "Unlike" : "Like"
      disabledTip: root.adapter !== null
        && root.adapter.accountWrites !== true
        ? String(root.adapter.signInRequiredReason ?? "") : ""
      tipSide: "bottom"
      onClicked: if (root.adapter !== null && root.track !== null
          && typeof root.adapter.setLiked === "function")
        root.adapter.setLiked(String(root.track.id ?? ""), !root.itemLiked)
    }
    // Downloaded slot: trailing lane after Like. Passive accent
    // indicator when downloaded; a real download button when not
    // (always visible in both states, not hover-gated) — except
    // in queue rows, which carry no download button at all (the
    // passive mark still shows a downloaded entry there).
    Item {
      id: downloadedIndicator

      anchors.verticalCenter: parent.verticalCenter
      visible: root.downloadCapable
        && (root.queueMode ? root.downloaded
          : (root.downloaded || root.canDownload))
      width: 16
      height: 16

      Icon {
        anchors.centerIn: parent
        visible: root.downloaded
        name: "download"
        size: 14
        colorKey: "accent"
        // Fades in when the track lands on disk live (and on first
        // bind), per motion policy.
        opacity: root.downloaded ? 0.7 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
      }
      IconButton {
        id: trackDownloadButton
        objectName: "trackRowDownloadButton"

        anchors.centerIn: parent
        visible: !root.downloaded && !root.queueMode
        opacity: root.hovered ? 1 : 0
        Behavior on opacity {
          enabled: MotionPolicy.enabled
          NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
        }
        enabled: root.hovered
        name: "download"
        slotSize: 28
        iconSize: 14
        flat: true
        takesFocus: false
        colorKey: "foreground_1"
        hoverColorKey: "accent"
        tipText: "Download"
        tipSide: "bottom"
        onClicked: if (root.adapter !== null && root.track !== null
            && typeof root.adapter.downloadTracks === "function")
          root.adapter.downloadTracks([root.track])
      }
      HoverHandler {
        id: downloadedHover
        enabled: root.downloaded && root.interactionsEnabled
          && !VbContext.contextMenu.hoverBlocked
      }

      Loader {
        // qmllint disable missing-property
        active: (root.downloaded && downloadedHover.hovered
            && root.interactionsEnabled)
          || (item !== null && item !== undefined && item.opacity > 0)
        // qmllint enable missing-property

        sourceComponent: Component {
          ToolTip {
            anchorItem: downloadedIndicator
            text: "Downloaded"
            open: root.downloaded && downloadedHover.hovered
              && root.interactionsEnabled
            side: "bottom"
          }
        }
      }
    }
    // Local-library trailing lane (hosts opt in): add-to-queue and
    // more-actions. Inert without a host listener; queue mutation
    // from YT rows stays context-menu only (BrowseItemMenu).
    IconButton {
      id: addToQueueButton

      anchors.verticalCenter: parent.verticalCenter
      visible: root.showAddToQueueButton && !root.queueMode && !root.downloadsMode
      opacity: root.hovered ? 1 : 0
      enabled: root.hovered && visible
      name: "plus"
      slotSize: 28
      iconSize: 14
      flat: true
      colorKey: "foreground_1"
      hoverColorKey: "accent"
      takesFocus: false
      tipText: "Add to queue"
      tipSide: "bottom"
      onClicked: root.addToQueueRequested(root.track)
    }
    IconButton {
      id: moreActionsButton

      anchors.verticalCenter: parent.verticalCenter
      visible: root.showMoreButton && !root.queueMode && !root.downloadsMode
      opacity: root.hovered ? 1 : 0
      enabled: root.hovered && visible
      name: "list"
      slotSize: 28
      iconSize: 14
      flat: true
      colorKey: "foreground_1"
      hoverColorKey: "accent"
      takesFocus: false
      tipText: "More actions"
      tipSide: "bottom"
      onClicked: root._requestMenu(root.track, root.siblings, moreActionsButton, 14, 14)
    }
    IconButton {
      id: downloadAction

      readonly property bool canRemove: root.adapter !== null
        && root.track !== null
        && typeof root.adapter.hasItemAction === "function"
        && root.adapter.hasItemAction(root.track, "removeDownload") === true

      anchors.verticalCenter: parent.verticalCenter
      // Remove-download only: saving lives on the downloaded slot
      // after Like (always visible), not duplicated here.
      visible: !root.queueMode && !root.downloadsMode
        && downloadAction.canRemove
      opacity: root.hovered ? 1 : 0
      enabled: root.hovered && visible
      actionable: visible
      name: "trash"
      slotSize: 28
      iconSize: 14
      flat: true
      colorKey: "foreground_1"
      hoverColorKey: "accent"
      takesFocus: false
      tipText: "Remove download"
      tipSide: "bottom"
      onClicked: root._requestMenu(root.track, root.siblings,
        downloadAction, 0, downloadAction.height)
    }
  }

  // Current queue entry only: the playback error (with its scope
  // wording) or the transient busy state, plus the same gated
  // Retry/Confirm intents the playback bar offers.
  Row {
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    anchors.leftMargin: 48
    anchors.rightMargin: 8
    anchors.bottomMargin: 4
    height: 24
    visible: root.showQueueError
    spacing: Ui.s

    Text {
      anchors.verticalCenter: parent.verticalCenter
      width: Math.max(80, parent.width - retryButton.visible * 72
        - confirmButton.visible * 86)
      text: root.adapter !== null ? String(root.adapter.playbackErrorText ?? "") : ""
      color: Ui.solid("red")
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontS
      elide: Text.ElideRight
      maximumLineCount: 1
    }
    Button {
      focusRing: false
      id: retryButton

      anchors.verticalCenter: parent.verticalCenter
      width: implicitWidth
      variant: "outline"
      label: "Retry"
      takesFocus: false
      visible: root.adapter !== null && root.adapter.errorRetryable === true
      onClicked: if (root.adapter !== null
          && typeof root.adapter.retryPlayback === "function")
        root.adapter.retryPlayback()
    }
    Button {
      focusRing: false
      id: confirmButton

      anchors.verticalCenter: parent.verticalCenter
      width: implicitWidth
      variant: "primary"
      label: "Confirm"
      takesFocus: false
      visible: root.adapter !== null && root.adapter.canConfirmContent === true
      onClicked: if (root.adapter !== null
          && typeof root.adapter.confirmContent === "function")
        root.adapter.confirmContent()
    }
  }
  }

  // Episode line 3 content (Loader-gated above): partial =
  // 3px bar + remaining label, played = "Played", otherwise a
  // one-line description snippet. All inside the text column.
  component EpisodeLine3Content: Item {
    width: parent ? parent.width : 0
    height: 16

    Row {
      anchors.fill: parent
      spacing: Ui.s
      visible: root.episodePartial

      ProgressBar {
        objectName: "trackProgressBar"

        anchors.verticalCenter: parent.verticalCenter
        width: Math.max(48,
          parent.width - episodeRemaining.implicitWidth - Ui.s)
        height: 3
        value: root.episodeProgress
        fillColor: Ui.solid("accent")
      }
      Text {
        id: episodeRemaining

        objectName: "episodeRemainingText"

        anchors.verticalCenter: parent.verticalCenter
        text: root.episodeRemainingText
        color: Ui.tint("foreground_1", 0.5)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontXs
        maximumLineCount: 1
      }
    }
    Text {
      objectName: "episodePlayedText"

      anchors.verticalCenter: parent.verticalCenter
      visible: root.episodePlayed
      text: "Played"
      color: Ui.tint("foreground_1", 0.5)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      maximumLineCount: 1
    }
    Text {
      objectName: "episodeDescriptionText"

      anchors.verticalCenter: parent.verticalCenter
      width: parent.width
      visible: root.episodeLayout && !root.episodePartial
        && !root.episodePlayed
      text: root.track !== null ? String(root.track.description ?? "") : ""
      color: Ui.tint("foreground_1", 0.45)
      font.family: Ui.fontFamily
      font.pixelSize: Ui.fontXs
      elide: Text.ElideRight
      maximumLineCount: 1
    }
  }
}
