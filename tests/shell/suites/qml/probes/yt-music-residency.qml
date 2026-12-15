pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.ytMusic

// Residency probe: drives the real controller against the fake
// backend (private socket) through 8 search pages (730 unique items,
// overlapping pages) and 5 playlist pages (2500 items), then reports
// the resident caps. Expected: searchItems == 500 (trimmed oldest,
// first retained unique index 230), detailTracks == 2000 (last
// window), continuations consumed to exhaustion. Then the backend
// denies playback through its capabilities and every playback intent
// must be answered locally (notification) without a backend command.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }
  property var controller: null
  property int phase: 0
  property int searchPages: 0
  property int detailPages: 0
  property var timer: null

  Component.onCompleted: {
    YtMusicApp.show()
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

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    root.controller = c
    if (!c.backendReady) return
    if (root.phase === 0) {
      root.phase = 1
      c.editSearchQuery("beat")
      c.runSearch()
      return
    }
    if (root.phase === 1) {
      if (c.searchLoading) return
      if (c.searchContinuation !== "" && root.searchPages < 8) {
        root.searchPages++
        c.loadMoreSearch()
        return
      }
      kv("search.count", c.searchItems.length)
      kv("search.firstId", c.searchItems.length > 0 ? String(c.searchItems[0].id ?? "") : "")
      kv("search.lastId", c.searchItems.length > 0
        ? String(c.searchItems[c.searchItems.length - 1].id ?? "") : "")
      kv("search.continuation", c.searchContinuation)
      kv("search.pagesFetched", root.searchPages + 1)
      root.phase = 2
      c.openItem({ kind: "playlist", id: "pl-page", title: "Fake Playlist" })
      return
    }
    if (root.phase === 2) {
      if (c.detailLoading) return
      if (c.detailContinuation !== "" && root.detailPages < 5) {
        root.detailPages++
        c.loadMoreDetail()
        return
      }
      kv("detail.count", c.detailTracks.length)
      kv("detail.firstId", c.detailTracks.length > 0 ? String(c.detailTracks[0].id ?? "") : "")
      kv("detail.lastId", c.detailTracks.length > 0
        ? String(c.detailTracks[c.detailTracks.length - 1].id ?? "") : "")
      kv("detail.pagesFetched", root.detailPages + 1)
      kv("socket.path", String(c.backend.socketPath ?? ""))
      kv("gate.canPlayBefore", c.canPlay)
      root.phase = 3
      c._call("fakeDisablePlayback", {}, function() { }, null)
      return
    }
    if (root.phase === 3) {
      if (c.canPlay) return
      const row = { kind: "track", id: "t-1", title: "One", artist: "A" }
      c.playTracks([row], 0)
      c.activateItem(row, [row])
      c.playDetail()
      c.togglePlay()
      c.nextTrack()
      c.playQueueEntry(1)
      kv("gate.notice", c.notifyText.indexOf("no authorized audio source") >= 0)
      kv("gate.unplayableQueueable", c._queueable({ kind: "track", id: "x", playable: false }))
      kv("gate.playableQueueable", c._queueable({ kind: "track", id: "x" }))
      root.phase = 4
      c._call("fakeCounts", {}, function(counts) {
        kv("gate.sent", ["playTracks", "playCollection", "togglePlay", "play", "next",
          "playQueueEntry"].map(function(k) { return Number(counts[k] ?? 0) })
          .reduce(function(a, b) { return a + b }, 0))
        done("")
      }, function(error) { done(String(error.message ?? "fakeCounts failed")) })
    }
  }
}
