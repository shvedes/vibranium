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
        if (fm.dir !== probe.fixture || fm.rows.length !== 3) return
        if (!probe.selectFile(fm, "clip.mp4")) return
        probe.phase = 1
        probe.retries = 0
        return
      }
      const loader = probe.findNamed(fm.window.contentItem, "fileManagerPreviewVideo")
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
        probe.finish()
      }
    }
  }
}
