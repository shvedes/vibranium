// Probe: LyricsPane externally managed acquisition (MPD Player contract).
//
// The MPD backend is the sole lyrics acquisition owner for the MPD
// Player: the shared pane runs with externalLyrics=true and must consume
// owner-reported pending/ready/none/error states through its
// externalState property, seeding from the shared NowPlaying lyrics
// cache — never issuing its own LRCLIB request. This probe constructs
// the real pane offscreen with a fake player and drives the state
// machine, asserting the pane stays pending (and issues no request)
// while the owner is pending, applies the seeded cache on ready,
// reports none on absent, and falls back to embedded player metadata
// text on error. The default (autonomous) mode is covered by the other
// lyrics suites and is not exercised here.

import QtQuick
import qs.common
import "common/NowPlaying.js" as NP

Item {
  id: root

  width: 640
  height: 480

  property string fakeTitle: "ZzzNoSuchSong98765"
  property string externalStateNow: "pending"

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  QtObject {
    id: fakePlayer

    readonly property string trackTitle: root.fakeTitle
    readonly property string trackArtist: "Nobody"
    readonly property string trackAlbum: "Nothing"
    property var metadata: ({})
    readonly property real length: 100
    readonly property bool lengthSupported: true
  }

  LyricsPane {
    id: pane

    anchors.fill: parent
    player: fakePlayer
    position: 0
    playing: false
    active: true
    externalLyrics: true
    externalState: root.externalStateNow
  }

  Timer {
    id: step1

    interval: 600
    onTriggered: {
      kv("pending.status", pane.status)
      kv("pending.requestNull", pane._request === null || pane._request === undefined)
      // Owner seeds the shared cache, then flips to ready.
      const key = NP.lyricsCacheKey(root.fakeTitle, "Nobody", "Nothing", 100)
      NP.lyricsCachePut(key, { synced: true, lines: [{ t: 1, x: "seeded line" }] })
      root.externalStateNow = "ready"
      step2.start()
    }
  }

  Timer {
    id: step2

    interval: 300
    onTriggered: {
      kv("ready.status", pane.status)
      kv("ready.lines", pane.lines ? pane.lines.length : -1)
      kv("ready.firstText", pane.lines && pane.lines.length > 0 ? pane.lines[0].x : "")
      root.externalStateNow = "none"
      step3.start()
    }
  }

  Timer {
    id: step3

    interval: 300
    onTriggered: {
      kv("none.status", pane.status)
      fakePlayer.metadata = { "xesam:asText": "plain line one\nplain line two" }
      root.externalStateNow = "error"
      step4.start()
    }
  }

  Timer {
    id: step4

    interval: 300
    onTriggered: {
      kv("error.status", pane.status)
      kv("error.lines", pane.lines ? pane.lines.length : -1)
      console.log("##DONE##")
    }
  }

  Component.onCompleted: step1.start()
}
