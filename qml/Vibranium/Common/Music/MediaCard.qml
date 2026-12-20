pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// One browse card for every kind (track, album, artist, playlist,
// page), mirroring MediaPlayer's recentCard: the picture fills the
// whole 1:1 card edge-to-edge and title+subtitle ride a
// translucent strip at its foot, with hover shown as a tint over
// the picture plus a brightened border. Clicking a track plays it
// in its section; any other kind opens its detail page.
Rectangle {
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
  property int cardWidth: 168
  // Round crop (artist tiles) and letter fallback instead of the
  // kind glyph: local-library hosts opt in.
  property bool round: false
  property bool initialFallback: false
  // Hover play circle (local album cards): plays through
  // adapter.playAlbum(album) when present, else playRequested.
  property bool showPlayButton: false
  signal playRequested(var item)
  signal menuRequested(var item, Item anchor, real x, real y)
  signal activateRequested(var item)
  // Artist-page album/single cards: the artist name is the page
  // itself, so the strip shows the release year instead.
  property bool preferYearSubtitle: false

  readonly property var item: root.modelData ?? ({})
  // Local album entries carry no kind; the album name is the kind.
  readonly property string kind: String(root.item.kind
    ?? (root.item.album !== undefined && root.item.album !== "" ? "album" : "track"))
  readonly property bool hovered: cardHover.hovered
    && !VbContext.contextMenu.hoverBlocked
  readonly property real hoverElevation: root.hovered ? 1 : 0
  readonly property bool unavailable: root.item.playable === false
  readonly property string subtitleText: root.preferYearSubtitle
    && Number(root.item.year ?? 0) > 0
    ? String(Math.round(Number(root.item.year)))
    : String(root.item.subtitle ?? root.item.artist ?? root.kind)
  readonly property var fallbackIconItem: fallbackIcon
  readonly property var artItem: art
  readonly property var stripArtItem: stripArt
  readonly property var nameStripItem: nameStrip
  readonly property var titleTextItem: cardTitle
  readonly property var subtitleTextItem: cardSubtitle
  readonly property bool hiddenItem: root.adapter !== null
    && typeof root.adapter.isItemHidden === "function"
    && root.adapter.isItemHidden(root.item)
  // Completion latch for the fade-out: the card leaves the flow
  // only once its opacity lands at 0 (flipping visible
  // mid-tween would freeze the tween where it is).
  property bool _fadeDone: false
  onHiddenItemChanged: if (!root.hiddenItem) root._fadeDone = false
  onOpacityChanged: if (root.hiddenItem && root.opacity <= 0.01)
    root._fadeDone = true

  // Solid tile color from the surface (mood/nav tiles carry no
  // artwork; the color IS the tile). Transparent when absent.
  readonly property color tileColor: {
    const c = String(root.item.tileColor ?? "")
    return c !== "" ? c : "transparent"
  }

  width: root.cardWidth
  // In-place removal: a hidden card fades out at full size
  // (under MotionPolicy; snap when off), then drops out of the
  // flow in one step — neighbours never slide as it shrinks.
  // Round variant (artist tiles): a full circle picture with the
  // name strip below it, so the card is taller than wide.
  height: root._fadeDone ? 0 : root.cardWidth + (root.round ? 46 : 0)
  visible: !root.hiddenItem || !root._fadeDone
  radius: root.round ? 0 : RoundingPolicy.radius
  // Ground behind a transparent picture (recentCard precedent), or
  // the tile's solid color blended toward the theme ground
  // (raw API colors are garish against the dark theme).
  readonly property color tileFill: root.tileColor.a > 0
    ? Qt.tint(Ui.solid("background_2"),
        Qt.rgba(root.tileColor.r, root.tileColor.g, root.tileColor.b, 0.38))
    : Ui.solid("background_2")
  color: root.round ? "transparent" : root.tileFill
  border.width: root.round ? 0 : 1
  border.color: Ui.tint("foreground_0", root.hovered ? 0.30 : 0.12)
  opacity: root.hiddenItem ? 0
    : (root.unavailable || (root.adapter?.offline === true
      && root.item.offline !== true && root.item.local !== true && root.kind !== "folder") ? 0.55 : 1)
  clip: true

  // Armed after creation (see the fade latch): animating
  // every card's initial opacity on page loads would churn.
  property bool _collapseReady: false

  Behavior on opacity {
    enabled: MotionPolicy.enabled && root._collapseReady
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  Behavior on border.color {
    enabled: MotionPolicy.enabled
    ColorAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  Component.onCompleted: {
    root._ensureArt()
    root._collapseReady = true
  }
  onModelDataChanged: root._ensureArt()
  onAdapterChanged: root._ensureArt()
  Component.onDestruction: {
    const a = root.adapter
    if (a === null || a === undefined
        || typeof a.releaseArtworkFor !== "function") return
    if (root._artKey !== "") a.releaseArtworkFor(root._artKey, 192)
    if (root._stripKey !== "") a.releaseArtworkFor(root._stripKey, 24)
  }

  property string _artKey: ""
  property string _stripKey: ""
  property string _signalArtUrl: ""
  property string _signalStripUrl: ""

  readonly property string _artSource: root._signalArtUrl !== ""
    ? root._signalArtUrl : root._sourceFor(192)
  readonly property string _stripSource: root._signalStripUrl !== ""
    ? root._signalStripUrl : root._sourceFor(24)

  function _sourceFor(edge) {
    const a = root.adapter
    if (a === null || a === undefined || typeof a.artworkFor !== "function")
      return ""
    const r = a.artworkFor(root.item, edge)
    return r !== null && r !== undefined ? String(r.url ?? "") : ""
  }

  function _releaseKey(key, edge) {
    const a = root.adapter
    if (a !== null && a !== undefined && key !== ""
        && typeof a.releaseArtworkFor === "function")
      a.releaseArtworkFor(key, edge)
  }

  Connections {
    target: root.adapter
    ignoreUnknownSignals: true

    function onArtworkReady(key, url) {
      if (key === root._artKey) root._signalArtUrl = String(url ?? "")
      else if (key === root._stripKey) root._signalStripUrl = String(url ?? "")
    }
  }

  // Hover zoom: one progress drives both artwork layers (the
  // cover and its strip blur, same rect/center), in on hover and
  // back out on unhover — only once the cover is decoded, so an
  // unloaded tile never zooms its placeholder.
  property real _artZoomMix: root.hovered && art.status === Image.Ready ? 1 : 0
  Behavior on _artZoomMix {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.normalMs; easing.type: Easing.OutCubic }
  }
  readonly property real artZoomScale: 1 + 0.10 * root._artZoomMix

  function _ensureArt() {
    const a = root.adapter
    if (a === null || a === undefined || typeof a.artworkFor !== "function")
      return
    const pairs = [[192, "_artKey", "_signalArtUrl"],
      [24, "_stripKey", "_signalStripUrl"]]
    for (let i = 0; i < pairs.length; i++) {
      const edge = pairs[i][0]
      if (edge === 24 && root.round) continue
      const keyProp = pairs[i][1]
      const signalProp = pairs[i][2]
      const r = a.artworkFor(root.item, edge)
      const k = r !== null && r !== undefined ? String(r.key ?? "") : ""
      if (k === root[keyProp]) continue
      if (root[keyProp] !== "") root._releaseKey(root[keyProp], edge)
      root[keyProp] = k
      root[signalProp] = ""
      if (k !== "" && typeof a.ensureArtworkFor === "function")
        a.ensureArtworkFor(root.item, edge)
    }
  }

  function _invalidate(key, edge) {
    const a = root.adapter
    if (a !== null && a !== undefined && key !== ""
        && typeof a.invalidateArtworkFor === "function")
      a.invalidateArtworkFor(key, edge)
  }

  function _activate() {
    const a = root.adapter
    if (a !== null && a !== undefined
        && typeof a.activateItem === "function") {
      a.activateItem(root.item, root.siblings)
      return
    }
    if (a !== null && a !== undefined && root.kind === "artist"
        && typeof a.openArtist === "function") {
      a.openArtist(String(root.item.title ?? root.item.name ?? ""))
      return
    }
    if (a !== null && a !== undefined
        && typeof a.openAlbumEntry === "function"
        && root.item.album !== undefined) {
      a.openAlbumEntry(root.item)
      return
    }
    if (a !== null && a !== undefined
        && typeof a.openAlbum === "function") {
      const name = String(root.item.album ?? root.item.title ?? "")
      if (name !== "") {
        a.openAlbum(name, String(root.item.artist ?? ""))
        return
      }
    }
    root.activateRequested(root.item)
  }

  function _requestMenu(x, y) {
    const a = root.adapter
    if (a !== null && a !== undefined
        && typeof a.itemMenuRequested === "function")
      a.itemMenuRequested(root.item, root.siblings, root, x, y)
    else
      root.menuRequested(root.item, root, x, y)
  }

  HoverHandler {
    id: cardHover
  }

  // Square collections: picture full-bleed, name strip overlaid.
  // Round tiles: picture is the top square, masked to a circle;
  // the name strip sits below it as a sibling (see nameStrip).
  Item {
    id: picture

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    height: root.round ? root.cardWidth : parent.height
    clip: true
    // Layer (mask FBO) created only once the artwork is decoded:
    // creating every card's layer in the skeleton->content swap
    // frame was a visible hitch on big pages. Until then the
    // picture is an invisible image over the tile fill anyway.
    layer.enabled: (root.round || RoundingPolicy.radius > 0)
      && art.status === Image.Ready
    layer.smooth: true
    layer.effect: MultiEffect {
      maskEnabled: true
      maskSource: cardMask
      maskThresholdMin: 0.5
      maskSpreadAtMin: 0.5
    }

    Rectangle {
      anchors.fill: parent
      radius: root.round ? Math.round(width / 2) : 0
      color: root.tileFill
      visible: root.round
    }

    Image {
      id: art

      anchors.fill: parent
      asynchronous: true
      cache: true
      // Decode at the requested artwork edge (192, see _ensureArt)
      // instead of the thumbnail file's natural size.
      sourceSize.width: 192
      sourceSize.height: 192
      fillMode: Image.PreserveAspectCrop
      scale: root.artZoomScale
      source: root._artSource
      onStatusChanged: if (status === Image.Error)
        root._invalidate(root._artKey, 192)
      // Fade in when decoded instead of popping in one frame.
      opacity: art.status === Image.Ready ? 1 : 0
      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
    }
    // Cheap frosted-glass backdrop for the name strip: the same
    // cover decoded at 24px and upscaled into the strip region
    // (bilinear upscale reads as blur - no effect nodes, no extra
    // render targets). Pixel-aligned with `art` (same rect), so
    // the visible band is exactly the cover's bottom strip.
    Item {
      id: stripBlur

      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      height: 46
      clip: true
      visible: !root.round && art.status === Image.Ready && root._artKey !== ""

      Image {
        id: stripArt

        anchors.left: parent.left
        anchors.bottom: parent.bottom
        width: parent.width
        height: picture.height
        asynchronous: true
        cache: true
        sourceSize.width: 24
        sourceSize.height: 24
        fillMode: Image.PreserveAspectCrop
        scale: root.artZoomScale
        onStatusChanged: if (status === Image.Error)
          root._invalidate(root._stripKey, 24)
        source: root._stripSource
        opacity: art.opacity
      }
    }
    // One mask over picture and strip keeps both inside corners.
    Rectangle {
      id: cardMask

      anchors.fill: parent
      radius: root.round ? Math.round(picture.width / 2) : root.radius
      color: "#000000"
      visible: false
      layer.enabled: picture.layer.enabled
      layer.smooth: true
    }
    Icon {
      id: fallbackIcon

      anchors.centerIn: parent
      // Center within the picture area above the name strip, not
      // the whole card (the strip overlays the bottom 46px).
      anchors.verticalCenterOffset: root.round ? 0 : -nameStrip.height / 2
      visible: art.status !== Image.Ready && !root.initialFallback
      name: root.kind === "artist" ? "music-artist"
        : root.kind === "album" ? "music-album"
        : root.kind === "playlist" ? "list" : root.kind === "folder" ? "folder" : "music-track"
      // Solid-color tiles get a bigger, contrast-aware glyph
      // (dark on light fills, light on dark ones).
      size: root.tileColor.a > 0 ? 56 : 26
      colorKey: root.tileColor.a > 0
        ? ((0.2126 * root.tileFill.r + 0.7152 * root.tileFill.g
            + 0.0722 * root.tileFill.b) > 0.55
            ? "background_0" : "foreground_0")
        : "foreground_1"
      opacity: root.tileColor.a > 0 ? 0.9 : 0.5
    }

    Text {
      anchors.centerIn: parent
      anchors.verticalCenterOffset: root.round ? 0 : -nameStrip.height / 2
      visible: root.initialFallback && art.status !== Image.Ready
      text: (String(root.item.title ?? root.item.album ?? "?").charAt(0) || "?").toUpperCase()
      color: Ui.solid("accent")
      font.family: Ui.fontFamily
      font.pixelSize: 40
      font.bold: true
    }

    // Hover tint over the picture, below the name strip.
    Rectangle {
      anchors.fill: parent
      color: Ui.tint("foreground_0", 0.10)
      opacity: root.hovered ? 1 : 0

      Behavior on opacity {
        enabled: MotionPolicy.enabled
        NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
      }
    }

  }

  Rectangle {
    id: nameStrip

    anchors.left: parent.left
    anchors.right: parent.right
    y: root.round ? picture.height : root.height - 46
    height: 46
    // Frosted where the blurred cover sits behind it; the full
    // 0.9 ground where there is no artwork to blur.
    color: root.round ? "transparent"
      : Ui.tint("background_0", stripBlur.visible ? 0.78 : 0.92)

    Column {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      anchors.margins: 8
      spacing: 1

      // Overflowing lines ride at natural width (the card clips)
      // and marquee on hover, looping: hold 300ms, scroll to the
      // end (slow acceleration, a linear middle at reading
      // speed, slow deceleration into the end), hold 300ms,
      // scroll back the same way. Leaving glides back from
      // wherever it is.
      Text {
        id: cardTitle

        readonly property real overflow: Math.max(0, implicitWidth - parent.width)
        readonly property bool hoverScroll: root.hovered && overflow > 0
          && MotionPolicy.enabled
        // Travel profile: the first/last 15% ease in/out at half
        // the cruising speed on average, the middle 70% runs
        // linear at 35px/s (the playback bar's crawl speed) so
        // it can be read while moving.
        readonly property real _easeDistance: overflow * 0.15
        readonly property real _midDistance: overflow * 0.7
        readonly property int _easeMs: MotionPolicy.scaled(
          Math.max(30, Math.round(2 * _easeDistance / 0.035)))
        readonly property int _midMs: MotionPolicy.scaled(
          Math.max(30, Math.round(_midDistance / 0.035)))

        width: implicitWidth

        SequentialAnimation {
          id: titleMarquee

          running: cardTitle.hoverScroll
          loops: Animation.Infinite

          PauseAnimation { duration: MotionPolicy.scaled(300) }
          NumberAnimation {
            target: cardTitle
            property: "x"
            to: -cardTitle._easeDistance
            duration: cardTitle._easeMs
            easing.type: Easing.InQuad
          }
          NumberAnimation {
            target: cardTitle
            property: "x"
            to: -(cardTitle._easeDistance + cardTitle._midDistance)
            duration: cardTitle._midMs
            easing.type: Easing.Linear
          }
          NumberAnimation {
            target: cardTitle
            property: "x"
            to: -cardTitle.overflow
            duration: cardTitle._easeMs
            easing.type: Easing.OutQuad
          }
          PauseAnimation { duration: MotionPolicy.scaled(300) }
          NumberAnimation {
            target: cardTitle
            property: "x"
            to: -cardTitle.overflow + cardTitle._easeDistance
            duration: cardTitle._easeMs
            easing.type: Easing.InQuad
          }
          NumberAnimation {
            target: cardTitle
            property: "x"
            to: -cardTitle._easeDistance
            duration: cardTitle._midMs
            easing.type: Easing.Linear
          }
          NumberAnimation {
            target: cardTitle
            property: "x"
            to: 0
            duration: cardTitle._easeMs
            easing.type: Easing.OutQuad
          }
        }
        NumberAnimation {
          id: titleReturn

          target: cardTitle
          property: "x"
          to: 0
          easing.type: Easing.OutCubic
        }
        Connections {
          target: root

          function onHoveredChanged() {
            if (!root.hovered) {
              titleMarquee.stop()
              titleReturn.duration = Math.max(1,
                Math.round(Math.abs(cardTitle.x) / 0.035))
              titleReturn.start()
            }
          }
        }
        text: String(root.item.title ?? root.item.album ?? "")
        color: Ui.tint("foreground_0", 0.92)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontM
        font.bold: true
        maximumLineCount: 1
      }
      Text {
        id: cardSubtitle

        readonly property real overflow: Math.max(0, implicitWidth - parent.width)
        readonly property bool hoverScroll: root.hovered && overflow > 0
          && MotionPolicy.enabled
        readonly property real _easeDistance: overflow * 0.15
        readonly property real _midDistance: overflow * 0.7
        readonly property int _easeMs: MotionPolicy.scaled(
          Math.max(30, Math.round(2 * _easeDistance / 0.035)))
        readonly property int _midMs: MotionPolicy.scaled(
          Math.max(30, Math.round(_midDistance / 0.035)))

        width: implicitWidth

        SequentialAnimation {
          id: subtitleMarquee

          running: cardSubtitle.hoverScroll
          loops: Animation.Infinite

          PauseAnimation { duration: MotionPolicy.scaled(300) }
          NumberAnimation {
            target: cardSubtitle
            property: "x"
            to: -cardSubtitle._easeDistance
            duration: cardSubtitle._easeMs
            easing.type: Easing.InQuad
          }
          NumberAnimation {
            target: cardSubtitle
            property: "x"
            to: -(cardSubtitle._easeDistance + cardSubtitle._midDistance)
            duration: cardSubtitle._midMs
            easing.type: Easing.Linear
          }
          NumberAnimation {
            target: cardSubtitle
            property: "x"
            to: -cardSubtitle.overflow
            duration: cardSubtitle._easeMs
            easing.type: Easing.OutQuad
          }
          PauseAnimation { duration: MotionPolicy.scaled(300) }
          NumberAnimation {
            target: cardSubtitle
            property: "x"
            to: -cardSubtitle.overflow + cardSubtitle._easeDistance
            duration: cardSubtitle._easeMs
            easing.type: Easing.InQuad
          }
          NumberAnimation {
            target: cardSubtitle
            property: "x"
            to: -cardSubtitle._easeDistance
            duration: cardSubtitle._midMs
            easing.type: Easing.Linear
          }
          NumberAnimation {
            target: cardSubtitle
            property: "x"
            to: 0
            duration: cardSubtitle._easeMs
            easing.type: Easing.OutQuad
          }
        }
        NumberAnimation {
          id: subtitleReturn

          target: cardSubtitle
          property: "x"
          to: 0
          easing.type: Easing.OutCubic
        }
        Connections {
          target: root

          function onHoveredChanged() {
            if (!root.hovered) {
              subtitleMarquee.stop()
              subtitleReturn.duration = Math.max(1,
                Math.round(Math.abs(cardSubtitle.x) / 0.035))
              subtitleReturn.start()
            }
          }
        }
        // Duplicate suppression: search artist items carry the
        // name as both title and artist — don't render it twice.
        visible: root.subtitleText.trim() !== ""
          && root.subtitleText.trim() !== String(root.item.title ?? "").trim()
        text: root.subtitleText
        color: Ui.tint("foreground_0", 0.65)
        font.family: Ui.fontFamily
        font.pixelSize: Ui.fontS
        maximumLineCount: 1
      }
    }
  }


  MouseArea {
    anchors.fill: parent
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    hoverEnabled: true
    cursorShape: Qt.PointingHandCursor
    onClicked: mouse => {
      if (mouse.button === Qt.RightButton)
        root._requestMenu(mouse.x, mouse.y)
      else if (!root.unavailable)
        root._activate()
    }
  }

  // Hover play circle (local album cards): own hit area above the
  // card click surface.
  Item {
    x: root.width - width - 10
    y: root.height - height - 56
    width: 40
    height: 40
    opacity: root.showPlayButton && root.hovered ? 1 : 0
    visible: opacity > 0.01
    z: 2

    Behavior on opacity {
      enabled: MotionPolicy.enabled
      Glide { ms: Ui.fastMs }
    }

    Rectangle {
      anchors.fill: parent
      radius: 20
      color: playArea.pressed ? Ui.tint("accent", 0.75)
        : playArea.containsMouse ? Qt.lighter(Ui.solid("accent"), 1.2)
        : Ui.solid("accent")

      Behavior on color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
    }
    Icon {
      anchors.centerIn: parent
      name: "play"
      size: 18
      colorKey: "background_0"
    }
    MouseArea {
      id: playArea
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: {
        const a = root.adapter
        if (a !== null && a !== undefined
            && typeof a.playAlbum === "function"
            && root.item.album !== undefined && root.item.album !== null
            && String(root.item.album) !== "") {
          a.playAlbum(String(root.item.album))
          return
        }
        root.playRequested(root.item)
      }
    }
  }
}
