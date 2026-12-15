// Probe: the shared kit LyricsPanel in embedded mode (MPD Player
// hosting) owns its slide presentation from lyricsVisible, like
// YT Music's overlay mode: closing keeps the panel presented and
// painted while _slide travels to 0, and unpresents only on the
// slide animation's completion edge — never in one frame.

import QtQuick
import qs.common
import qs.common.music

Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }

  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var panel: null
  property bool midSampled: false
  property bool reopenMidSampled: false

  QtObject {
    id: fakePlayer

    readonly property string trackTitle: "Breathe In"
    readonly property string trackArtist: "Low Roar"
    readonly property string trackAlbum: "Once in a Long While"
    property var metadata: ({})
    readonly property real length: 454
    readonly property bool lengthSupported: true
  }

  QtObject {
    id: fake

    property bool lyricsVisible: true
    property string lyricsStatus: "none"
    property bool lyricsReady: false
    property bool lyricsUnavailable: true
    property string lyricsPaneState: "none"
    property var currentTrack: ({ title: "Breathe In", artist: "Low Roar" })
    property var currentSong: null
    property var playerAdapter: fakePlayer
    property real position: 0
    property bool isPlaying: false
    property bool seekable: false

    function seekTo(seconds) {}
  }

  Window {
    id: win

    width: 800
    height: 600
    visible: true
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    const comp = Qt.createComponent(Qt.resolvedUrl("common/music/LyricsPanel.qml"))
    root.panel = comp.createObject(win.contentItem, {
      adapter: fake, embedded: true, x: 0, y: 0, width: 800, height: 500 })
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
    const p = root.panel
    if (p === null || p === undefined) return

    if (root.phase === 0) {
      root.waitFrames++
      if (!(p.panelPresent === true && p._slide === 1)) {
        if (root.waitFrames < 180) return
        kv("open.present", false)
        done("")
        return
      }
      kv("open.present", true)
      kv("open.slide", p._slide)
      root.waitFrames = 0
      fake.lyricsVisible = false
      root.phase = 1
      return
    }

    if (root.phase === 1) {
      root.waitFrames++
      if (!root.midSampled && p._slide > 0.02 && p._slide < 0.98) {
        root.midSampled = true
        kv("close.midSlide", Math.round(p._slide * 100) / 100)
        kv("close.presentDuring", p.panelPresent === true)
        kv("close.visibleDuring", p.visible === true)
      }
      if (p.panelPresent === false) {
        kv("close.midSampled", root.midSampled)
        kv("close.unpresented", true)
        kv("close.finalSlide", p._slide)
        root.waitFrames = 0
        fake.lyricsVisible = true
        root.phase = 2
        return
      }
      if (root.waitFrames >= 300) {
        kv("close.midSampled", root.midSampled)
        kv("close.unpresented", false)
        done("")
      }
      return
    }

    if (root.phase === 2) {
      root.waitFrames++
      if (!root.reopenMidSampled && p.panelPresent === true
          && p._slide > 0.02 && p._slide < 0.98) {
        root.reopenMidSampled = true
        kv("reopen.presented", true)
        kv("reopen.midSlide", Math.round(p._slide * 100) / 100)
      }
      if (p._slide === 1 && p.panelPresent === true) {
        kv("reopen.presented", root.reopenMidSampled)
        kv("reopen.done", true)
        root.phase = 3
        return
      }
      if (root.waitFrames >= 300) {
        kv("reopen.presented", root.reopenMidSampled)
        kv("reopen.done", false)
        done("")
      }
      return
    }

    // Real controller: lyrics are overlay state, never a routed
    // view — opening leaves the page untouched, navigating closes.
    if (root.phase === 3) {
      const comp = Qt.createComponent(
        Qt.resolvedUrl("features/apps/mpdPlayer/MpdPlayerController.qml"))
      const c = comp.createObject(root, {})
      kv("ctrl.created", c !== null)
      if (c === null) { done(""); return }
      const v0 = c.view
      kv("ctrl.initialClosed", c.lyricsVisible === false)
      c.toggleLyrics()
      kv("ctrl.toggleOpens", c.lyricsVisible === true)
      kv("ctrl.viewUnchangedOnOpen", c.view === v0)
      c.setView("search")
      kv("ctrl.navCloses", c.lyricsVisible === false)
      kv("ctrl.viewAfterNav", c.view)
      c.toggleLyrics()
      c.closeLyrics()
      kv("ctrl.closeLyrics", c.lyricsVisible === false)
      c.destroy()
      done("")
      return
    }
  }
}
