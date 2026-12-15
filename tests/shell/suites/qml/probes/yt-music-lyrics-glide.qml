pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.ytMusic

// Lyrics-glide probe: with the fake backend's synced two-line sheet
// (cues at 0s and 4s), park the playhead just before the second cue,
// let playback cross it, and sample the incoming delegate's scale
// and the view's contentY every timer tick. A smooth switch shows
// intermediate scale values over several samples and distinct
// contentY steps; a one-frame switch lands on the final values at
// the first sample after the cue change. Drives the real facade
// window against the fake private backend. Also grab the composited
// transcript twice during the transition to detect stale pixels.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }
  property int phase: 0
  property var timer: null
  property var panel: null
  property var pane: null
  property var view: null
  property var line0: null
  property var line1: null
  property int samples: 0
  property int intermediate: 0
  property bool outgoingIntermediate: false
  property bool stableFontMetrics: true
  property bool firstLineBold: false
  property bool secondLineBold: false
  property var contentYs: ({})
  property int grabsRequested: 0
  property int grabsSaved: 0
  property double initialOpenAt: 0
  property bool watchingAnchor: false
  property bool anchorOvershot: false

  Connections {
    target: YtMusicApp.controller

    function onPositionChanged() {
      if (root.watchingAnchor && target.position >= 4)
        root.anchorOvershot = true
    }
  }

  function grabFrame() {
    const path = Quickshell.env("XDG_RUNTIME_DIR") + "/lyrics-glide-" + root.grabsRequested + ".png"
    root.grabsRequested++
    root.pane.parent.grabToImage(result => {
      if (result.saveToFile(path)) root.grabsSaved++
    })
  }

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

  function named(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    for (const child of item.children) {
      const match = root.named(child, name)
      if (match !== null) return match
    }
    return null
  }

  function findView(item) {
    if (item === null || item === undefined) return null
    if (typeof item.positionViewAtBeginning === "function"
        && typeof item.itemAtIndex === "function") return item
    for (const child of item.children) {
      const match = root.findView(child)
      if (match !== null) return match
    }
    return null
  }

  function findLine(item, text) {
    if (item === null || item === undefined) return null
    if (item.text === text) return item
    for (const child of item.children) {
      const match = root.findLine(child, text)
      if (match !== null) return match
    }
    return null
  }

  function call(cmd, args) {
    const c = YtMusicApp.controller
    c._call(cmd, args, function() { }, function() { })
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    if (!c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return

    if (root.phase === 0) {
      root.call("fakeSetTrack", { trackId: "fake-track-1", durationSec: 300 })
      root.phase = 1
      return
    }
    if (root.phase === 1) {
      if (String(c.currentTrack?.id ?? "") !== "fake-track-1") return
      root.call("fakeSetLyrics", { status: "ready" })
      root.phase = 2
      return
    }
    if (root.phase === 2) {
      if (c.lyricsStatus !== "ready") return
      c.toggleLyrics()
      root.phase = 3
      return
    }
    if (root.phase === 3) {
      root.panel = root.named(win.contentRoot, "ytMusicLyricsPanel")
      if (root.panel === null) return
      root.pane = root.panel.lyricsPaneItem
      if (root.pane === null || root.pane.status !== "ready") return
      if (root.initialOpenAt === 0) root.initialOpenAt = Date.now()
      if (Date.now() - root.initialOpenAt < 400) return
      c.setLyricsVisible(false)
      root.phase = 31
      return
    }
    if (root.phase === 31) {
      if (root.panel.panelPresent) return
      c.setLyricsVisible(true)
      root.phase = 32
      return
    }
    if (root.phase === 32) {
      if (!root.pane.active || root.panel.slideOffset > 0.5) return
      kv("glide.reopenFollowReady", !root.pane._freshSheet)
      root.view = root.findView(root.pane)
      root.line0 = root.findLine(root.pane, "Fake first line")
      root.line1 = root.findLine(root.pane, "Fake second line")
      root.firstLineBold = root.line0?.font.bold === true
      root.secondLineBold = root.line1?.font.bold === true
      kv("glide.paneReady", root.pane.status === "ready")
      kv("glide.viewFound", root.view !== null)
      kv("glide.linesFound", root.line0 !== null && root.line1 !== null)
      kv("glide.animOn", root.pane.animOn === true)
      kv("glide.currentBefore", root.pane.currentIndex)
      root.call("fakeSetPosition", { positionSec: 0 })
      root.phase = 4
      return
    }
    if (root.phase === 4) {
      if (c.position < 3) return
      root.watchingAnchor = true
      root.phase = 5
      c._call("fakeSetPosition", { positionSec: 3.3 }, function() {
        // The reply and the new playback snapshot are separate messages.
        // The next probe tick reads the state after the anchor lands.
      }, function(error) { root.done(String(error.message)) })
      return
    }
    if (root.phase === 5) {
      if (Number(c.snapshot.positionSec) !== 3.3) return
      root.watchingAnchor = false
      kv("glide.anchorStayedBelowCue", !root.anchorOvershot)
      root.phase = 6
      return
    }
    if (root.phase === 6) {
      // Playback (fake state: playing) crosses the 4s cue in real
      // time; sample until the incoming line settles at scale 1.
      if (root.pane.currentIndex < 1) return
      root.samples++
      const s1 = root.line1 !== null ? root.line1.scale : -1
      const s0 = root.line0 !== null ? root.line0.scale : -1
      root.stableFontMetrics = root.stableFontMetrics
        && root.line0?.font.bold === root.firstLineBold
        && root.line1?.font.bold === root.secondLineBold
      if (s0 > root.pane.quietScale + 0.02 && s0 < 0.98) root.outgoingIntermediate = true
      if (s1 > 0.02 && s1 < 0.98) root.intermediate++
      if (s1 < 0.98 && ((root.grabsRequested === 0 && root.intermediate === 1)
          || (root.grabsRequested === 1 && root.intermediate === 4)))
        root.grabFrame()
      if (root.view !== null)
        root.contentYs[Math.round(root.view.contentY * 10) / 10] = true
      if ((s1 >= 0.999 && root.samples > 2 && root.grabsSaved === 2) || root.samples >= 60) {
        kv("glide.samples", root.samples)
        kv("glide.intermediateSamples", root.intermediate)
        kv("glide.smoothSwitch",
          root.intermediate >= 3
            && Object.keys(root.contentYs).length >= 3)
        kv("glide.settledFullScale", s1 > 0.98)
        kv("glide.outgoingIntermediate", root.outgoingIntermediate)
        kv("glide.stableFontMetrics", root.stableFontMetrics)
        kv("glide.current", root.pane.currentIndex)
        done("")
      }
    }
  }
}
