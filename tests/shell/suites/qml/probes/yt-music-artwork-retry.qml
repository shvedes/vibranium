pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import qs.features.apps.ytMusic

// Artwork-retry probe: drives the real controller against the fake
// backend with cards whose artwork fails once (protocol error), once
// (empty path), drops the connection mid-request, and then loses the
// cached file behind a remembered path. Every visible card (and a
// track row) must still finish with a decoded image: failures retry
// with backoff, a reconnect re-requests wanted keys, and a dead
// cached path is invalidated and re-requested.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }

  function findAll(item, name, out) {
    if (item === null || item === undefined) return
    if (item.objectName === name) out.push(item)
    for (const child of item.children) root.findAll(child, name, out)
  }

  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var controllerRef: null
  property var cards: []
  property var row: null
  property var vanishRow: null
  property var cardComponent: null
  property var rowComponent: null
  property var queueRow: null
  property var bar: null
  property var barComponent: null
  property bool sawMidFade: false
  property bool sawMidOldSettled: false
  property bool sawZoomMid: false
  property bool sawZoomFull: false
  property bool sawZoomBack: false
  property bool zoomStripMatches: true

  readonly property string errorUrl: "http://fake/art-error.jpg"
  readonly property string emptyUrl: "http://fake/art-empty.jpg"
  readonly property string disconnectUrl: "http://fake/art-disconnect.jpg"
  readonly property string rowErrorUrl: "http://fake/art-row-error.jpg"
  readonly property string vanishUrl: "http://fake/art-vanish.jpg"

  Window {
    id: win

    width: 1200
    height: 800
    visible: true
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    YtMusicApp.show()
    root.cardComponent = Qt.createComponent(
      Qt.resolvedUrl("common/music/MediaCard.qml"))
    root.rowComponent = Qt.createComponent(
      Qt.resolvedUrl("common/music/TrackRow.qml"))
    root.barComponent = Qt.createComponent(
      Qt.resolvedUrl("common/music/PlaybackBar.qml"))
    root.timer = Qt.createQmlObject(
      'import QtQuick; Timer { interval: 30; repeat: true; running: true }',
      root)
    root.timer.triggered.connect(root.tick)
  }

  function done(error) {
    kv("probe.error", error)
    timer.stop()
    console.log("##DONE##")
    Qt.quit()
  }

  function makeCard(url, x, y, title) {
    const card = root.cardComponent.createObject(win.contentItem, {
      modelData: { kind: "album", id: "MPRE" + title.replace(/\W/g, ""),
        title: title, artworkUrl: url },
      controller: root.controllerRef, x: x, y: y })
    root.cards.push(card)
    return card
  }

  function makeRow(url, x, y) {
    const row = root.rowComponent.createObject(win.contentItem, {
      modelData: { kind: "track", id: "artRowError", title: "Row Error",
        artist: "Fake Artist", artworkUrl: url },
      controller: root.controllerRef, x: x, y: y, width: 700, height: 52 })
    root.row = row
    return row
  }

  function makeVanishRow() {
    const row = root.rowComponent.createObject(win.contentItem, {
      modelData: { kind: "track", id: "artVanishRow", title: "Vanish Row",
        artist: "Fake Artist", artworkUrl: root.vanishUrl },
      controller: root.controllerRef, x: 16, y: 320, width: 700, height: 52 })
    root.vanishRow = row
    return row
  }

  function makeQueueRow() {
    const row = root.rowComponent.createObject(win.contentItem, {
      modelData: { entryId: "entry-1", queueIndex: 0,
        track: { kind: "track", id: "dQw4w9WgXcQ", title: "Queued Song",
          artist: "Fake Artist", durationSec: 228,
          artworkUrl: root.vanishUrl } },
      controller: root.controllerRef, queueMode: true,
      x: 16, y: 380, width: 500, height: 52 })
    root.queueRow = row
    return row
  }

  function makeBar() {
    const bar = root.barComponent.createObject(win.contentItem, {
      controller: root.controllerRef, x: 0, y: 560, width: 1200, height: 76 })
    root.bar = bar
    return bar
  }

  function cardReady(card) {
    return card !== null && card !== undefined
      && card.artItem !== null && card.artItem !== undefined
      && card.artItem.status === Image.Ready
  }

  function rowReady() {
    return root.row !== null && root.row.thumbArtItem !== null
      && root.row.thumbArtItem !== undefined
      && root.row.thumbArtItem.status === Image.Ready
  }

  function allReady() {
    if (root.cards.length === 0) return false
    for (let i = 0; i < root.cards.length; i++) {
      if (!root.cardReady(root.cards[i])) return false
    }
    return root.rowReady()
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    root.controllerRef = c
    if (!c.backendReady) return

    if (root.phase === 0) {
      root.phase = 1
      c._call("fakeArtworkFailOnce", { url: root.errorUrl }, function() {
        c._call("fakeArtworkEmptyOnce", { url: root.emptyUrl }, function() {
          c._call("fakeArtworkDisconnectOnce",
            { url: root.disconnectUrl }, function() {
              c._call("fakeArtworkFailOnce", { url: root.rowErrorUrl },
                function() {
                  root.makeCard(root.errorUrl, 16, 16, "Error")
                  root.makeCard(root.emptyUrl, 200, 16, "Empty")
                  root.makeCard(root.disconnectUrl, 384, 16, "Disconnect")
                  root.makeCard(root.vanishUrl, 568, 16, "Vanish")
                  root.makeRow(root.rowErrorUrl, 16, 240)
                  root.waitFrames = 0
                  root.phase = 2
                }, function() { done("arm row failure failed") })
            }, function() { done("arm disconnect failed") })
        }, function() { done("arm empty failed") })
      }, function() { done("arm failure failed") })
      return
    }

    if (root.phase === 2) {
      root.waitFrames++
      if (!root.allReady() && root.waitFrames < 900) return
      kv("art.initialReady", root.allReady())
      for (let i = 0; i < root.cards.length; i++)
        kv("art.card" + i + "Ready", root.cardReady(root.cards[i]))
      kv("art.rowReady", root.rowReady())
      if (!root.allReady()) { done(""); return }
      c._call("fakeDeleteArtwork", {}, function() {
        root.makeVanishRow()
        root.waitFrames = 0
        root.phase = 3
      }, function() { done("delete artwork failed") })
      return
    }

    if (root.phase === 3) {
      root.waitFrames++
      const againReady = root.vanishRow !== null
        && root.vanishRow.thumbArtItem !== null
        && root.vanishRow.thumbArtItem !== undefined
        && root.vanishRow.thumbArtItem.status === Image.Ready
      const firstReady = root.cards.length > 3
        ? root.cardReady(root.cards[3]) : false
      if ((!againReady || !firstReady) && root.waitFrames < 900) return
      kv("art.vanishAgainReady", againReady)
      kv("art.vanishFirstReady", firstReady)
      kv("art.allReady", root.allReady() && againReady)
      if (!againReady || !firstReady) { root.phase = 99 }
      else root.phase = 4
      return
    }

    if (root.phase === 4) {
      if (!c.backendReady) return
      c._call("fakeCounts", {}, function(counts) {
        const req = counts.artworkUrlRequests ?? {}
        kv("art.requestsError", Number(req[root.errorUrl] ?? 0))
        kv("art.requestsEmpty", Number(req[root.emptyUrl] ?? 0))
        kv("art.requestsDisconnect", Number(req[root.disconnectUrl] ?? 0))
        kv("art.requestsRowError", Number(req[root.rowErrorUrl] ?? 0))
        kv("art.requestsVanish", Number(req[root.vanishUrl] ?? 0))
        root.makeQueueRow()
        const q = root.queueRow
        kv("queue.titleWidth", q !== null ? q.titleColumnItem.width : -1)
        kv("queue.downloadHidden", q !== null
          && q.downloadButtonItem.visible === false)
        const removeBtns = []
        if (q !== null) root.findAll(q, "queueRemoveButton", removeBtns)
        kv("queue.hoverRemoveAbsent", removeBtns.length === 0)
        // Hover zoom drive: the probe cannot hover, so it drives
        // the card's one zoom progress directly (the binding to
        // hovered+Ready is the same edge the watcher feeds).
        if (root.cards.length > 0) root.cards[0]._artZoomMix = 1
        root.waitFrames = 0
        root.phase = 46
      }, function() { done("counts failed") })
      root.phase = 45
      return
    }

    if (root.phase === 46) {
      root.waitFrames++
      const card = root.cards.length > 0 ? root.cards[0] : null
      const scale = card !== null ? card.artItem.scale : 1
      if (card !== null && card.stripArtItem !== null
          && card.stripArtItem !== undefined
          && card.stripArtItem.scale !== scale)
        root.zoomStripMatches = false
      if (scale > 1.001 && scale < 1.09) root.sawZoomMid = true
      if (scale >= 1.09) {
        root.sawZoomFull = true
        card._artZoomMix = 0
        root.waitFrames = 0
        root.phase = 47
        return
      }
      if (root.waitFrames >= 900) {
        kv("zoom.midSeen", root.sawZoomMid)
        kv("zoom.fullSeen", root.sawZoomFull)
        kv("zoom.backSeen", root.sawZoomBack)
        kv("zoom.stripMatches", root.zoomStripMatches)
        root.phase = 99
      }
      return
    }

    if (root.phase === 47) {
      root.waitFrames++
      const card = root.cards.length > 0 ? root.cards[0] : null
      const scale = card !== null ? card.artItem.scale : 1
      if (card !== null && card.stripArtItem !== null
          && card.stripArtItem !== undefined
          && card.stripArtItem.scale !== scale)
        root.zoomStripMatches = false
      if (scale > 1.001 && scale < 1.09) root.sawZoomMid = true
      if (scale <= 1.001 && root.sawZoomFull) root.sawZoomBack = true
      if (!root.sawZoomBack && root.waitFrames < 900) return
      kv("zoom.midSeen", root.sawZoomMid)
      kv("zoom.fullSeen", root.sawZoomFull)
      kv("zoom.backSeen", root.sawZoomBack)
      kv("zoom.stripMatches", root.zoomStripMatches)
      if (!root.sawZoomBack) { root.phase = 99; return }
      root.makeBar()
      c._call("fakeSetTrack", { trackId: "fade-track-1",
        title: "Fade One", artworkUrl: "http://fake/banner-wide.jpg" },
        function() {
          root.waitFrames = 0
          root.phase = 5
        }, function() { done("fade track 1 failed") })
      root.phase = 55
      return
    }

    if (root.phase === 5) {
      root.waitFrames++
      const settled = root.bar !== null
        ? String(root.bar.artworkSettledSource ?? "") : ""
      const landed = settled.indexOf("fake-banner-wide") >= 0
        && root.bar.artworkSettledItem !== null
        && root.bar.artworkSettledItem.status === Image.Ready
      if (!landed && root.waitFrames < 900) return
      kv("fade.firstLanded", landed)
      if (!landed) { root.phase = 99; return }
      root.waitFrames = 0
      c._call("fakeSetTrack", { trackId: "fade-track-2",
        title: "Fade Two", artworkUrl: "http://fake/banner-tall.jpg" },
        function() { root.phase = 6 }, function() { done("fade track 2 failed") })
      root.phase = 55
      return
    }

    if (root.phase === 6) {
      root.waitFrames++
      const top = root.bar !== null ? root.bar.artworkTopItem : null
      const settled = root.bar !== null
        ? String(root.bar.artworkSettledSource ?? "") : ""
      const op = top !== null && top !== undefined ? top.opacity : 0
      if (op > 0.01 && op < 0.99) {
        root.sawMidFade = true
        if (settled.indexOf("fake-banner-wide") >= 0)
          root.sawMidOldSettled = true
      }
      const swapped = settled.indexOf("fake-banner-tall") >= 0 && op === 0
      if (!swapped && root.waitFrames < 900) return
      kv("fade.midSeen", root.sawMidFade)
      kv("fade.midSettledOld", root.sawMidOldSettled)
      kv("fade.settledTall", swapped)
      done("")
      return
    }

    if (root.phase === 99) {
      kv("art.allReady", false)
      done("")
    }
  }
}
