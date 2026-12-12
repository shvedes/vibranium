pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.fileManager

// The preview has no transport bar: the picture toggles playback, the seek
// lane appears under the pointer, and audio is permanently muted.
Item {
  id: probe

  readonly property string fixture: Quickshell.env("VB_FM_VIDEO_DIR")
  readonly property var holder: FileManagerApp.controller?.window ?? null
  property int phase: 0
  property int retries: 0

  function report(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  function findNamed(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    const children = item.children ?? []
    for (let i = 0; i < children.length; ++i) {
      const hit = probe.findNamed(children[i], name)
      if (hit !== null) return hit
    }
    return null
  }

  function selectFile(fm, name) {
    const index = fm.rows.findIndex(row => row.name === name)
    if (index < 0) return false
    fm._selectIndex(index, 0, true)
    return true
  }

  function finish() {
    console.log("##DONE##")
    probeTimer.stop()
  }

  Component.onCompleted: {
    FileManagerApp.setPref("preview", true)
    FileManagerApp.openPath(probe.fixture)
  }

  Timer {
    id: probeTimer
    running: true
    repeat: true
    interval: 40

    onTriggered: {
      const fm = probe.holder
      if (!fm || fm.loading) return
      if (probe.phase === 0) {
        if (fm.dir !== probe.fixture || fm.rows.length !== 4) return
        if (!probe.selectFile(fm, "clip.mp4")) return
        probe.phase = 1
        probe.retries = 0
        return
      }
      const loader = probe.findNamed(fm.window.contentItem, "fileManagerPreviewVideo")
      const gif = probe.findNamed(fm.window.contentItem, "fileManagerPreviewGif")
      const item = loader?.item ?? null
      const seek = item === null ? null : probe.findNamed(item, "fileManagerPreviewSeek")
      const surface = item === null ? null
        : probe.findNamed(item, "fileManagerPreviewVideoSurface")
      if (probe.phase === 1) {
        if (item !== null && item.hasVideo && item.playing) {
          probe.report("videoPlaying", true)
          probe.report("videoMuted", item.audioOutput.muted === true
            && item.audioOutput.volume === 0)
          probe.report("transportFound", seek !== null && surface !== null)
          probe.report("noVolumeControls",
            probe.findNamed(item, "fileManagerPreviewVolume") === null
            && probe.findNamed(item, "fileManagerPreviewMute") === null)
          probe.report("seekHidden", seek !== null && !seek.visible)
          probe.report("trackThin", seek?.background?.height === 7)
          probe.report("noThumb", seek !== null && seek.handle === null)
          if (surface === null) {
            probe.report("clickPaused", false)
            probe.finish()
            return
          }
          // The surface's onClicked is pinned by the static suite; emitting a
          // typed MouseEvent from a probe is not possible, so drive the same
          // handler the click calls.
          item._togglePlayback()
          probe.phase = 2
          probe.retries = 0
          return
        }
        if (++probe.retries > 250) {
          probe.report("videoPlaying", false)
          probe.finish()
        }
        return
      }
      if (probe.phase === 2) {
        if (item !== null && !item.playing) {
          probe.report("clickPaused", true)
          item._togglePlayback()
          probe.phase = 3
          probe.retries = 0
          return
        }
        if (++probe.retries > 250) {
          probe.report("clickPaused", false)
          probe.finish()
        }
        return
      }
      if (probe.phase === 3) {
        if (item !== null && item.playing) {
          probe.report("clickResumed", true)
          seek.moved(1000)
          probe.phase = 4
          probe.retries = 0
          return
        }
        if (++probe.retries > 250) {
          probe.report("clickResumed", false)
          probe.finish()
        }
        return
      }
      if (probe.phase === 4) {
        // MPEG-4 seeking completes asynchronously; wait for the reported
        // position instead of racing the decoder.
        if (item !== null && item.positionMs < 900 && ++probe.retries < 50) return
        probe.report("seekApplied", item !== null && item.positionMs >= 900)
        if (!probe.selectFile(fm, "note.txt")) return
        probe.phase = 5
        probe.retries = 0
        return
      }
      if (probe.phase === 5) {
        if (loader !== null && loader.item !== null && ++probe.retries < 50) return
        probe.report("videoReleased", loader === null || loader.item === null)
        probe.phase = 6
        probe.retries = 0
        return
      }
      if (probe.phase === 6) {
        if (!probe.selectFile(fm, "anim.gif")) {
          if (++probe.retries > 250) {
            probe.report("gifPlaying", false)
            probe.report("gifFillsFrame", false)
            probe.report("gifAspectPreserved", false)
            probe.finish()
          }
          return
        }
        probe.phase = 7
        probe.retries = 0
        return
      }
      if (probe.phase === 7) {
        // GIFs play like videos but with no transport chrome at all.
        if (gif !== null && gif.status === Image.Ready && gif.playing) {
          probe.report("gifPlaying", true)
          probe.report("gifAnimated", gif.frameCount > 1)
          probe.report("gifNoTransport", item === null)
          // AnimatedImage paints at natural size; the item scale must
          // carry it to the frame extent on at least one axis.
          probe.report("gifFillsFrame",
            Math.abs(gif.width * gif.scale - gif.parent.width) < 2
            || Math.abs(gif.height * gif.scale - gif.parent.height) < 2)
          // The 320x180 fixture must keep its aspect: a two-dimensional
          // sourceSize would squash the movie into that exact box.
          probe.report("gifAspectPreserved",
            gif.implicitHeight > 0
            && Math.abs(gif.implicitWidth / gif.implicitHeight - 16 / 9) < 0.01)
          if (!probe.selectFile(fm, "note.txt")) {
            probe.report("gifReleased", false)
            probe.finish()
            return
          }
          probe.phase = 8
          probe.retries = 0
          return
        }
        if (++probe.retries > 250) {
          probe.report("gifPlaying", false)
          probe.report("gifAnimated", false)
          probe.report("gifNoTransport", item === null)
          probe.report("gifFillsFrame", false)
          probe.report("gifAspectPreserved", false)
          probe.finish()
        }
        return
      }
      if (probe.phase === 8) {
        if (gif !== null && gif.status === Image.Null) {
          probe.report("gifReleased", true)
          probe.finish()
          return
        }
        if (++probe.retries > 50) {
          probe.report("gifReleased", false)
          probe.finish()
        }
      }
    }
  }
}
