pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Effects
import Vibranium.Common.Ui 1.0

// Artwork image with demand lifecycle owned here: the adapter
// resolves the input (normalized track, raw local song, browse item,
// album entry, or a direct artworkUrl) to a cache {key, url} through
// artworkFor, this instance registers demand for the key through
// ensureArtworkFor, and releases it when the key changes or the
// instance dies. The displayed URL binds the adapter's cached read
// (binding-observable caches) and is overridden by the artworkReady
// signal where the cache fills silently (MPD). Requests start from
// completion / input changes, never from inside the URL binding.
Item {
  id: root

  property var adapter: null
  // Compatibility name for hosts written against a concrete
  // controller property; new hosts bind `adapter`.
  property alias controller: root.adapter

  // Input shapes (first non-empty wins): normalized track, browse
  // item, raw local song, direct artwork URL, album + artist.
  property var track: null
  property var item: null
  property var song: null
  property string artworkUrl: ""
  property string album: ""
  property string albumArtist: ""

  property int edge: 96
  property string placeholderIcon: "music-track"
  // Corner rounding for the artwork pixels themselves (containers'
  // rectangular clip cannot round them). 0 = square, no layer cost;
  // per-corner overrides fall back to `radius` when negative.
  property int radius: 0
  property int radiusTopLeft: -1
  property int radiusTopRight: -1
  property int radiusBottomLeft: -1
  property int radiusBottomRight: -1
  readonly property bool _rounded: radius > 0 || radiusTopLeft > 0
    || radiusTopRight > 0 || radiusBottomLeft > 0 || radiusBottomRight > 0

  readonly property var pictureItem: artPicture
  readonly property bool ready: artPicture.status === Image.Ready

  layer.enabled: _rounded
  layer.smooth: true
  layer.effect: MultiEffect {
    maskEnabled: true
    maskSource: artMask
  }

  Rectangle {
    id: artMask

    anchors.fill: parent
    visible: false
    layer.enabled: root.layer.enabled
    layer.smooth: true
    color: "#000000"
    topLeftRadius: root.radiusTopLeft >= 0 ? root.radiusTopLeft : root.radius
    topRightRadius: root.radiusTopRight >= 0 ? root.radiusTopRight : root.radius
    bottomLeftRadius: root.radiusBottomLeft >= 0 ? root.radiusBottomLeft : root.radius
    bottomRightRadius: root.radiusBottomRight >= 0 ? root.radiusBottomRight : root.radius
  }

  clip: true

  function _input() {
    if (root.track !== null && root.track !== undefined) return root.track
    if (root.item !== null && root.item !== undefined) return root.item
    if (root.song !== null && root.song !== undefined) return root.song
    if (root.artworkUrl !== "") return { artworkUrl: root.artworkUrl }
    if (root.album !== "") return { album: root.album, artist: root.albumArtist }
    return null
  }

  function _artwork() {
    const a = root.adapter
    const input = root._input()
    if (a === null || a === undefined || input === null
        || typeof a.artworkFor !== "function")
      return { key: "", url: "" }
    const r = a.artworkFor(input, root.edge)
    return r !== null && r !== undefined
      ? { key: String(r.key ?? ""), url: String(r.url ?? "") }
      : { key: "", url: "" }
  }

  // The demand key this instance currently holds: released before a
  // new key is ensured, so a recycled delegate never strands the old
  // key's queued work nor double-counts the new one.
  property string _demandKey: ""
  property string _signalUrl: ""

  readonly property string artUrl: {
    if (root._signalUrl !== "") return root._signalUrl
    // Re-derive from the live inputs so binding-observable caches
    // (YT Music's published artwork paths) repaint when they fill.
    const input = root.track !== null && root.track !== undefined ? root.track
      : root.item !== null && root.item !== undefined ? root.item
      : root.song !== null && root.song !== undefined ? root.song
      : root.artworkUrl !== "" ? { artworkUrl: root.artworkUrl }
      : root.album !== "" ? { album: root.album, artist: root.albumArtist }
      : null
    const a = root.adapter
    if (a === null || a === undefined || input === null
        || typeof a.artworkFor !== "function")
      return ""
    const r = a.artworkFor(input, root.edge)
    return r !== null && r !== undefined ? String(r.url ?? "") : ""
  }

  function _release(key) {
    const a = root.adapter
    if (a !== null && a !== undefined && key !== ""
        && typeof a.releaseArtworkFor === "function")
      a.releaseArtworkFor(key, root.edge)
  }

  function refresh() {
    const key = root._artwork().key
    if (key === root._demandKey) return
    if (root._demandKey !== "") root._release(root._demandKey)
    root._demandKey = key
    root._signalUrl = ""
    const a = root.adapter
    const input = root._input()
    if (a !== null && a !== undefined && input !== null && key !== ""
        && typeof a.ensureArtworkFor === "function")
      a.ensureArtworkFor(input, root.edge)
  }

  Component.onCompleted: root.refresh()
  Component.onDestruction: {
    const a = root.adapter
    // Teardown order: the controller (this view's owner) may destruct
    // first, and a dying QML object's methods read back undefined.
    // The typeof check is the liveness gate — no session remains to
    // release demand into once the adapter is gone.
    if (a !== null && a !== undefined && root._demandKey !== ""
        && typeof a.releaseArtworkFor === "function")
      a.releaseArtworkFor(root._demandKey, root.edge)
  }
  onTrackChanged: root.refresh()
  onItemChanged: root.refresh()
  onSongChanged: root.refresh()
  onArtworkUrlChanged: root.refresh()
  onAlbumChanged: root.refresh()
  onAlbumArtistChanged: root.refresh()
  onEdgeChanged: root.refresh()
  onAdapterChanged: root.refresh()

  Connections {
    target: root.adapter
    ignoreUnknownSignals: true

    function onArtworkReady(key, url) {
      if (key === root._demandKey) root._signalUrl = String(url ?? "")
    }
  }

  Image {
    id: artPicture

    anchors.fill: parent
    asynchronous: true
    cache: true
    fillMode: Image.PreserveAspectCrop
    sourceSize.width: Math.max(1, root.edge)
    sourceSize.height: Math.max(1, root.edge)
    source: root.artUrl
    onStatusChanged: {
      if (status === Image.Error && root.artUrl !== "") {
        const a = root.adapter
        if (a !== null && a !== undefined && root._demandKey !== ""
            && typeof a.invalidateArtworkFor === "function")
          a.invalidateArtworkFor(root._demandKey, root.edge)
      }
    }
  }
  Icon {
    anchors.centerIn: parent
    visible: artPicture.status !== Image.Ready
    name: root.placeholderIcon
    size: Math.min(48, Math.max(14, Math.round(parent.height * 0.4)))
    colorKey: "foreground_1"
    opacity: 0.35
  }
}
