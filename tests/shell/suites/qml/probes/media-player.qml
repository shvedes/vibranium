// Probe: the real MediaPlayerBackend client + VideoPreviewQueue against
// the built vb-media-player (VIBRANIUM_MEDIA_PLAYER_BACKEND), offscreen.
// Drives probe/still/strip/overview through the same objects the window
// uses and reports sheet URLs + whether an Image can decode them.
import QtQuick
import Quickshell
import qs.features.apps.mediaPlayer

Item {
  id: probe
  width: 900
  height: 640

  property string videoPath: String(Quickshell.env("MP_TEST_VIDEO") ?? "")
  property string audioPath: String(Quickshell.env("MP_TEST_AUDIO") ?? "")
  property bool probeDone: false
  property bool stillDone: false
  property int ticks: 0

  function kv(k, v) { console.log("##KV## " + k + "=" + v) }
  function done() { console.log("##DONE##") }

  MediaPlayerBackend {
    id: backend
    Component.onCompleted: startSession()
    onReadyChanged: {
      if (ready) {
        kv("backend_ready", "true")
        backend.probe(probe.videoPath, function(result) {
          probe.kv("probe_fps", String(result.frameRate))
          probe.kv("probe_duration", String(result.durationMs))
          probe.probeDone = true
        }, function(error) {
          probe.kv("probe_error", String(error?.code ?? "failed"))
          probe.probeDone = true
        })
        queue.requestStrip(probe.videoPath, 1000)
        queue.requestOverview(probe.videoPath, 6000)
        queue.request(stillConsumer, probe.videoPath, -1)
      }
    }
  }

  QtObject {
    id: stillConsumer
    property string frame: ""
    function acceptFrame(key, value) {
      stillConsumer.frame = value
      probe.stillDone = true
    }
  }

  VideoPreviewQueue {
    id: queue
    backend: backend
  }

  Image {
    id: sheetImage
    source: queue.stripSheet !== null ? queue.stripSheet.url : ""
    onStatusChanged: {
      if (status === Image.Ready) kv("sheet_image_ready", "true")
      else if (status === Image.Error) kv("sheet_image_error", "true")
    }
  }

  Timer {
    id: poll
    interval: 100
    running: true
    repeat: true
    onTriggered: {
      probe.ticks++
      const stripOk = queue.stripSheet !== null && queue.stripSheet.url !== ""
      const ovOk = queue.overviewSheet !== null && queue.overviewSheet.url !== ""
      if (probe.ticks % 20 === 0) {
        kv("tick_strip", String(stripOk))
        kv("tick_overview", String(ovOk))
        kv("tick_still", String(probe.stillDone))
      }
      if (probe.probeDone && stripOk && ovOk && probe.stillDone) {
        kv("strip_url", String(queue.stripSheet.url).slice(0, 40))
        kv("overview_url", String(queue.overviewSheet.url).slice(0, 40))
        kv("still_url", String(stillConsumer.frame).slice(0, 40))
        poll.stop()
        done()
      } else if (probe.ticks > 200) {
        kv("timeout_probe", String(probe.probeDone))
        kv("timeout_strip", String(stripOk))
        kv("timeout_overview", String(ovOk))
        kv("timeout_still", String(probe.stillDone))
        poll.stop()
        done()
      }
    }
  }
}
