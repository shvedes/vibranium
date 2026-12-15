pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import qs.features.apps.ytMusic

// Crossfade settings probe: the PLAYBACK row is a commit-on-release
// slider (0..12s, step 0.5, "Off" at zero) bound to the confirmed
// settingsGet value; one settingsSet per release; a backend
// refusal shows inline and leaves the confirmed value standing.
// Ends with the playback bar's crossfading hint.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }

  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var slider: null
  property int settingsSetBefore: -1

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

  function findAll(item, name, out) {
    if (item === null || item === undefined) return
    if (item.objectName === name) out.push(item)
    for (const child of item.children) root.findAll(child, name, out)
  }

  function findOne(item, name) {
    const out = []
    root.findAll(item, name, out)
    return out.length > 0 ? out[0] : null
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    if (!c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return

    if (root.phase === 0) {
      c.openSettings()
      root.phase = 1
      return
    }

    if (root.phase === 1) {
      root.waitFrames++
      if (root.slider === null)
        root.slider = root.findOne(win.contentRoot, "ytMusicCrossfadeSlider")
      const ready = root.slider !== null
        && c.settings.crossfadeSec !== undefined
      if (!ready && root.waitFrames < 900) return
      kv("xfade.found", root.slider !== null)
      if (!ready) { root.phase = 99; return }
      kv("xfade.commitOnRelease", root.slider.commitOnRelease === true)
      kv("xfade.range", [root.slider.from, root.slider.to,
        root.slider.step].join("|"))
      kv("xfade.initialValue", root.slider.value)
      kv("xfade.initialReadout", root.slider.readout)
      const bar = win.playbackBarItem
      kv("vol.laneWidth", bar !== null && bar.volumeLaneItem
        ? bar.volumeLaneItem.width : -1)
      kv("vol.fitsCluster", bar !== null && bar.volumeLaneItem
        && bar.volumeLaneItem.x + bar.volumeLaneItem.width
          <= bar.rightGroupItem.width)
      kv("vol.laneHeight", bar !== null && bar.volumeLaneItem
        ? bar.volumeLaneItem.height : -1)
      kv("win.minimumWidth", win.surface !== null
        && win.surface !== undefined ? win.surface.minimumWidth : -1)
      c.settings = Object.assign({}, c.settings, { crossfadeSec: 4.5 })
      root.waitFrames = 0
      root.phase = 2
      return
    }

    if (root.phase === 2) {
      root.waitFrames++
      if (root.slider.value !== 4.5 && root.waitFrames < 300) return
      kv("xfade.confirmed45Readout", root.slider.readout)
      kv("xfade.confirmed45Value", root.slider.value)
      c._call("fakeCounts", {}, function(counts) {
        root.settingsSetBefore = Number(counts.settingsSet ?? 0)
        root.slider.moved(6.0)
        root.waitFrames = 0
        root.phase = 3
      }, function() { done("counts failed") })
      return
    }

    if (root.phase === 3) {
      root.waitFrames++
      const landed = Number(c.settings.crossfadeSec ?? -1) === 6
        && !c.settingBusy("crossfadeSec")
      if (!landed && root.waitFrames < 900) return
      kv("xfade.afterWriteValue", c.settings.crossfadeSec)
      kv("xfade.afterWriteReadout", root.slider.readout)
      if (!landed) { root.phase = 99; return }
      c._call("fakeCounts", {}, function(counts) {
        kv("xfade.writeCountDelta",
          Number(counts.settingsSet ?? 0) - root.settingsSetBefore)
        c._call("fakeCrossfadeFailOnce", {}, function() {
          root.slider.moved(9.0)
          root.waitFrames = 0
          root.phase = 4
        }, function() { done("arm fail failed") })
      }, function() { done("counts failed") })
      root.phase = 35
      return
    }

    if (root.phase === 4) {
      root.waitFrames++
      const err = c.settingError("crossfadeSec")
      if (err === "" && root.waitFrames < 900) return
      kv("xfade.errorText", err)
      kv("xfade.valueAfterRefusal", root.slider.value)
      kv("xfade.readoutAfterRefusal", root.slider.readout)
      if (err === "") { root.phase = 99; return }
      root.slider.moved(9.0)
      root.waitFrames = 0
      root.phase = 5
      return
    }

    if (root.phase === 5) {
      root.waitFrames++
      const landed = Number(c.settings.crossfadeSec ?? -1) === 9
        && c.settingError("crossfadeSec") === ""
        && !c.settingBusy("crossfadeSec")
      if (!landed && root.waitFrames < 900) return
      kv("xfade.retryValue", c.settings.crossfadeSec)
      kv("xfade.retryReadout", root.slider.readout)
      if (!landed) { root.phase = 99; return }
      c._call("fakeSetCrossfading", { value: true }, function() {
        root.waitFrames = 0
        root.phase = 6
      }, function() { done("crossfading set failed") })
      return
    }

    if (root.phase === 6) {
      // The bar carries no crossfading hint, even mid-fade.
      root.waitFrames++
      if (root.waitFrames < 10) return
      const hint = root.findOne(win.playbackBarItem,
        "playbackCrossfadingHint")
      kv("xfade.hintVisible", hint !== null && hint.visible === true)
      // Signed-in title: a published account name renders
      // accent-colored after "Signed in as".
      const acct = Object.assign({}, c.account,
        { state: "signedIn", name: "Fake User" })
      c.snapshot = Object.assign({}, c.snapshot,
        { authenticated: true, account: acct })
      root.waitFrames = 0
      root.phase = 7
      return
    }

    if (root.phase === 7) {
      root.waitFrames++
      const status = root.findOne(win.contentRoot, "ytMusicAccountStatus")
      const expected = "Signed in as <font color=\""
        + Ui.solid("accent") + "\"><b>Fake User</b></font>"
      const named = status !== null && status.text === expected
      if (!named && root.waitFrames < 300) return
      kv("acct.titleMarkupOk", named)
      const cookie = root.findOne(win.contentRoot, "ytMusicCookieField")
      const card = root.findOne(win.contentRoot, "ytMusicSettingsCard")
      kv("acct.cookieAligns", cookie !== null && status !== null
        && card !== null
        && Math.abs(cookie.mapToItem(card, 0, 0).x
          - status.mapToItem(card, 0, 0).x) < 0.5)
      c._call("fakeSetPlaybackState", { state: "seeking" }, function() {
        root.waitFrames = 0
        root.phase = 8
      }, function() { done("buffering set failed") })
      return
    }

    if (root.phase === 8) {
      root.waitFrames++
      const seek = win.playbackBarItem !== null
        && win.playbackBarItem !== undefined
        ? win.playbackBarItem.seekSliderItem : null
      const poleOp = seek !== null && seek.poleItem ? seek.poleItem.opacity : 0
      const ready = seek !== null && seek.busy === true && poleOp >= 0.44
      if (!ready && root.waitFrames < 300) return
      kv("buf.poleVisible", ready)
      kv("buf.fillFaded", seek !== null && seek.fillItem.opacity <= 0.05)
      kv("buf.trackElevated", seek !== null
        && String(seek.trackColor) === String(Ui.solid("background_3")))
      c.snapshot = Object.assign({}, c.snapshot,
        { state: "buffering", wantPlay: true,
          positionSec: 50, durationSec: 200,
          bufferedMs: 30000,
          track: { id: "ep12345678901", title: "Episode One",
            artist: "Fake Show", podcast: "Fake Show",
            albumId: "MPSPfakeShow00000001",
            durationSec: 200 } })
      root.waitFrames = 0
      root.phase = 9
      return
    }

    if (root.phase === 9) {
      root.waitFrames++
      const seek = win.playbackBarItem !== null
        && win.playbackBarItem !== undefined
        ? win.playbackBarItem.seekSliderItem : null
      const seg = seek !== null ? seek.bufferedItem : null
      const buffered = seg !== null && seg !== undefined
        && seg.visible === true && seg.width > 0
      if (!buffered && root.waitFrames < 300) return
      kv("buf.bufferedVisible", buffered)
      kv("buf.bufferedEnd", Math.round(c.bufferedEndSec))
      c._onSnapshot(Object.assign({}, c.snapshot,
        { state: "buffering", positionSec: 80, bufferedMs: 0 }))
      c._onSnapshot(Object.assign({}, c.snapshot,
        { state: "buffering", positionSec: 10, bufferedMs: 1000 }))
      kv("buf.bufferedLatched", Math.round(c.bufferedEndSec))
      kv("buf.titleDestKind",
        win.playbackBarItem.titleDestination?.kind ?? "")
      const playBtn = root.findOne(win.playbackBarItem,
        "ytMusicPlayButton")
      kv("buf.playGlyphWhileBuffering", playBtn !== null
        ? playBtn.name : "")
      kv("buf.playActionableWhileBuffering", playBtn !== null
        ? playBtn.actionable === true : false)
      c.seekTo(120)
      kv("buf.instantSeekPosition", c.position)
      const artistLine = win.playbackBarItem.artistLineItem
      if (artistLine !== null && artistLine !== undefined)
        artistLine._openArtist(artistLine.effectiveArtistId,
          artistLine.displayArtist)
      kv("buf.podcastRoutePage", c.page)
      done("")
      return
    }

    if (root.phase === 99) done("")
  }
}
