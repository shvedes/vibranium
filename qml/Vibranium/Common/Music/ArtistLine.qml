pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// The artist credit line, shared by the playback bar and every
// track row: per-artist segments when the track carries credits
// (or a composite display string that defensively splits), each
// linked segment independently accent+underlined on hover and
// opening its artist page; id-less segments render plain. With no
// credits array and a separator-free name, the legacy single-text
// whole-line link renders unchanged. Overflow clips at the right
// edge, keeping leading segments visible and clickable.
//
// Defensive splitting (restored queue entries / older cached
// tracks can carry one composite credit): split on ", ", " & ",
// word-bounded " x ", " and ", " feat. ", " ft. "; a credit's id
// stays with its FIRST sub-segment only. With no credits array the
// primary artistId links only the first sub-segment of the split
// display string; without separators the whole line links to
// artistId as before.
Item {
  id: root

  property var track: null
  // The hosting surface's controller (bound explicitly by the bar
  // and rows); artist clicks route through its openItem intent.
  property var adapter: null
  property alias controller: root.adapter
  property bool interactive: true
  // Font scale for hosts whose surrounding text runs scaled
  // (DetailPage's 1.3x collection hero); 1 keeps every other
  // surface pixel-identical.
  property real textScale: 1
  // Opt-in marquee (queue rows): overflow scrolls on hover, or
  // continuously while the host marks the entry active.
  property bool marqueeOnHover: false
  property bool marqueeActive: false
  // Marquee shadow tint: the host row's composited background,
  // so the fade patches blend instead of showing as boxes.
  property color shadowColor: Ui.solid("background_1")
  // Unlinked names (search bylines link only the primary artist)
  // resolve to their artist page by name on click.
  property bool resolveUnlinked: true
  // Right-click on a linked segment (host wires its context menu).
  signal contextRequested(var segment, Item anchor, real x, real y)
  // No-track placeholder rendering (bar): muted, never clickable.
  property bool mutedPlaceholder: false
  // Unavailable rows: dimmer than the plain muted tint, inert.
  property bool dimmed: false

  implicitWidth: parent ? parent.width : 0
  implicitHeight: artistText.implicitHeight
  clip: root.marqueeOnHover

  HoverHandler {
    id: lineHover
    enabled: !VbContext.contextMenu.hoverBlocked
  }

  readonly property real _overflow: Math.max(0,
    (root.segmented ? segRow.implicitWidth : artistText.implicitWidth)
      - root.width)
  readonly property real _easePx: _overflow * 0.15
  readonly property real _midPx: _overflow * 0.7
  readonly property int _easeMs: MotionPolicy.scaled(
    Math.max(30, Math.round(2 * _easePx / 0.035)))
  readonly property int _midMs: MotionPolicy.scaled(
    Math.max(30, Math.round(_midPx / 0.035)))
  property real _scrollX: 0

  SequentialAnimation on _scrollX {
    id: lineMarquee

    running: root.marqueeOnHover && root._overflow > 0.5
      && MotionPolicy.enabled
      && (lineHover.hovered || root.marqueeActive)
    loops: Animation.Infinite

    PauseAnimation { duration: MotionPolicy.scaled(300) }
    NumberAnimation {
      to: -root._easePx
      duration: root._easeMs
      easing.type: Easing.InQuad
    }
    NumberAnimation {
      to: -(root._easePx + root._midPx)
      duration: root._midMs
      easing.type: Easing.Linear
    }
    NumberAnimation {
      to: -root._overflow
      duration: root._easeMs
      easing.type: Easing.OutQuad
    }
    PauseAnimation { duration: MotionPolicy.scaled(300) }
    NumberAnimation {
      to: -root._overflow + root._easePx
      duration: root._easeMs
      easing.type: Easing.InQuad
    }
    NumberAnimation {
      to: -root._easePx
      duration: root._midMs
      easing.type: Easing.Linear
    }
    NumberAnimation {
      to: 0
      duration: root._easeMs
      easing.type: Easing.OutQuad
    }
  }
  NumberAnimation {
    id: lineReturn

    target: root
    property: "_scrollX"
    to: 0
    easing.type: Easing.OutCubic
  }
  Connections {
    target: lineHover

    function onHoveredChanged() {
      if (!lineHover.hovered && !root.marqueeActive) {
        lineMarquee.stop()
        lineReturn.duration = Math.max(1,
          Math.round(Math.abs(root._scrollX) / 0.035))
        lineReturn.start()
      }
    }
  }

  readonly property string displayArtist: root.track !== null
    ? String(root.track.artist ?? root.track.subtitle ?? "") : ""
  readonly property string artistId: root.track !== null
    ? String(root.track.artistId ?? "") : ""
  readonly property string podcastId: root.track !== null
    ? String(root.track.podcastId ?? "") : ""
  readonly property string podcastName: root.track !== null
    ? String(root.track.podcast ?? "") : ""
  // A show-name credit often carries no (or a channel) id; the
  // track's podcastId — or its MPSP albumId on player tracks,
  // which lose the podcast extras — is its real destination.
  readonly property string showId: root.podcastId !== "" ? root.podcastId
    : (root.track !== null
        && String(root.track.albumId ?? "").startsWith("MPSP")
      ? String(root.track.albumId) : "")

  function _effectiveId(id, name) {
    const sid = String(id ?? "")
    if (sid.startsWith("MPSP")) return sid
    if (root.showId !== ""
        && (String(name ?? "") === root.podcastName
          || String(name ?? "") === root.displayArtist))
      return root.showId
    return sid
  }
  readonly property string effectiveArtistId:
    root._effectiveId(root.artistId, root.displayArtist)
  readonly property bool clickable: root.interactive && !root.mutedPlaceholder
    && root.track !== null && root.displayArtist !== ""
    && (root.effectiveArtistId !== "" || root.resolveUnlinked)
  readonly property bool segmented: root.segments.length > 0
  readonly property bool linkHot: root.clickable && !root.segmented
    && artistMouse.containsMouse && !VbContext.contextMenu.hoverBlocked
  readonly property var legacyTextItem: artistText
  readonly property var segmentsItem: segClip

  readonly property var segments: {
    if (root.track === null) return []
    const out = []
    const credits = Array.isArray(root.track.artists) ? root.track.artists : []
    if (credits.length > 0) {
      for (let i = 0; i < credits.length; i++) {
        const subs = root._splitCredit(String(credits[i].name ?? ""))
        const effectiveId = root._effectiveId(
          String(credits[i].id ?? ""), String(credits[i].name ?? ""))
        for (let j = 0; j < subs.length; j++) {
          out.push({ name: subs[j],
            id: j === 0 ? effectiveId : "" })
        }
      }
      return out
    }
    const subs = root._splitCredit(root.displayArtist)
    if (subs.length <= 1) return []
    for (let j = 0; j < subs.length; j++)
      out.push({ name: subs[j],
        id: j === 0 ? root.effectiveArtistId : "" })
    return out
  }

  // Separators are space-anchored (word-bounded for x/and), so
  // names like "Alexandra" or "The xx" never split. Empty and
  // pure-separator pieces drop out.
  function _splitCredit(name) {
    const pieces = String(name ?? "").split(
      /(?:,\s*|\s+&\s+|\s+feat\.\s+|\s+ft\.\s+|\s+x\s+|\s+and\s+)/i)
    const out = []
    for (let i = 0; i < pieces.length; i++) {
      const piece = pieces[i].trim()
      if (piece !== "") out.push(piece)
    }
    return out
  }

  Text {
    id: artistText

    x: root._scrollX
    width: root.marqueeOnHover && root._overflow > 0
      ? implicitWidth : parent.width
    visible: !root.segmented
    text: root.displayArtist !== ""
      ? root.displayArtist : (root.mutedPlaceholder ? "Artist" : "")
    color: root.linkHot ? Ui.solid("accent")
      : root.dimmed ? Ui.tint("foreground_1", 0.35)
      : root.mutedPlaceholder ? Ui.tint("foreground_1", 0.45)
      : Ui.tint("foreground_1", 0.55)
    font.family: Ui.fontFamily
    font.pixelSize: Math.round(Ui.fontS * root.textScale)
    font.underline: root.linkHot
    elide: Text.ElideRight
    maximumLineCount: 1

    MouseArea {
      id: artistMouse

      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      width: Math.min(parent.implicitWidth, parent.width)
      height: parent.height
      enabled: root.clickable && !root.segmented
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      hoverEnabled: true
      cursorShape: enabled && containsMouse
        ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: (mouse) => {
        if (root.track === null) return
        if (mouse.button === Qt.RightButton)
          root.contextRequested(
            { id: root.effectiveArtistId, name: root.displayArtist },
            artistMouse, mouse.x, mouse.y)
        else
          root._openArtist(root.effectiveArtistId, root.displayArtist)
      }
    }
  }

  Item {
    id: segClip

    anchors.fill: parent
    visible: root.segmented
    clip: true

    Row {
      id: segRow

      x: root._scrollX

      Repeater {
        model: root.segments

        delegate: Row {
          id: segment

          required property var modelData
          required property int index

          readonly property string segId: String(segment.modelData.id ?? "")
          readonly property string segName: String(segment.modelData.name ?? "")
          readonly property bool segClickable: root.interactive
            && (segment.segId !== "" || root.resolveUnlinked)
          readonly property bool segHot: segment.segClickable
            && segMouse.containsMouse && !VbContext.contextMenu.hoverBlocked

          Text {
            anchors.verticalCenter: parent.verticalCenter
            visible: segment.index > 0
            text: ", "
            color: Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Math.round(Ui.fontS * root.textScale)
            textFormat: Text.PlainText
          }
          Text {
            anchors.verticalCenter: parent.verticalCenter
            text: segment.segName
            color: segment.segHot
              ? Ui.solid("accent")
              : root.dimmed ? Ui.tint("foreground_1", 0.35)
              : root.mutedPlaceholder ? Ui.tint("foreground_1", 0.45)
              : Ui.tint("foreground_1", 0.55)
            font.family: Ui.fontFamily
            font.pixelSize: Math.round(Ui.fontS * root.textScale)
            font.underline: segment.segHot
            textFormat: Text.PlainText

            MouseArea {
              id: segMouse

              anchors.fill: parent
              enabled: segment.segClickable
              acceptedButtons: Qt.LeftButton | Qt.RightButton
              hoverEnabled: true
              cursorShape: enabled && containsMouse
                ? Qt.PointingHandCursor : Qt.ArrowCursor
              onClicked: (mouse) => {
                if (mouse.button === Qt.RightButton)
                  root.contextRequested(
                    { id: segment.segId, name: segment.segName },
                    segMouse, mouse.x, mouse.y)
                else
                  root._openArtist(segment.segId, segment.segName)
              }
            }
          }
        }
      }
    }
  }

  // Marquee edge shadows (the player panel title lane): each
  // side fades in exactly while text is cut off there.
  Rectangle {
    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 40
    visible: root.marqueeOnHover
    opacity: Math.min(1, Math.max(0, -root._scrollX) / 40)
    gradient: Gradient {
      orientation: Gradient.Horizontal
      GradientStop { position: 0; color: root.shadowColor }
      GradientStop { position: 0.5; color: Ui.alpha(root.shadowColor, 0.45) }
      GradientStop { position: 1; color: Ui.alpha(root.shadowColor, 0) }
    }
  }
  Rectangle {
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    width: 40
    visible: root.marqueeOnHover
    opacity: Math.min(1, Math.max(0, root._overflow + root._scrollX) / 40)
    gradient: Gradient {
      orientation: Gradient.Horizontal
      GradientStop { position: 0; color: Ui.alpha(root.shadowColor, 0) }
      GradientStop { position: 0.5; color: Ui.alpha(root.shadowColor, 0.45) }
      GradientStop { position: 1; color: root.shadowColor }
    }
  }

  function _openArtist(id, name) {
    const a = root.adapter
    if (a === null || a === undefined) return
    if (id !== "" && typeof a.openItem === "function") {
      a.openItem({ kind: "artist", id: id, title: name })
      return
    }
    // Id-less segments resolve by name: YT Music searches for the
    // artist page, local controllers open their artist collection.
    if (typeof a.openArtistByName === "function")
      a.openArtistByName(name)
    else if (typeof a.openArtist === "function")
      a.openArtist(name)
  }
}
