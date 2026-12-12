// Bench: frontend adoption of a streamed directory listing.
//
// Feeds 10 000 synthetic entries through the window's real merge, sort,
// filter, identity-index and ListModel-diff path in the same 1 024-row batches
// the backend uses. It measures QML-side adoption only: native enumeration and
// IPC are covered by file-manager-listing.py. Run through
// file-manager-listing-model.sh; it prints ##KV## lines and ##DONE##.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1180
  height: 760

  readonly property int count: 10000
  readonly property int batchSize: 1024
  property var fm: null
  property int phase: 0
  property int tick: 0
  property var state: null
  property var batches: []
  property int batchIndex: 0
  property var samples: []
  property int firstVisibleMs: -1

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  function base64url(text) {
    return Qt.btoa(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
  }

  function median(values) {
    if (values.length === 0) return 0
    const sorted = values.slice().sort((a, b) => a - b)
    return sorted[Math.floor(sorted.length / 2)]
  }

  function buildBatches() {
    const rows = []
    for (let i = 0; i < probe.count; i++) {
      const path = "/bench/entry" + i + ".txt"
      rows.push({ path: path, pathKey: probe.base64url(path),
        name: "entry" + i + ".txt", kind: "document", mime: "text/plain",
        isDir: false, hidden: false, size: i, modified: i })
    }
    const out = []
    for (let start = 0; start < rows.length; start += probe.batchSize)
      out.push(rows.slice(start, start + probe.batchSize))
    return out
  }

  Component {
    id: fmComp
    FileManagerWindow {}
  }

  Component.onCompleted: {
    probe.fm = fmComp.createObject(probe, {})
    probe.phase = 1
    timer.start()
  }

  Timer {
    id: timer
    interval: 20
    repeat: true

    onTriggered: {
      probe.tick++
      if (probe.phase === 1) {
        if (probe.fm === null || probe.fm.dir === "" || probe.fm.loading) {
          if (probe.tick > 400) {
            probe.kv("probe.error", "initial load timeout")
            probe.done()
          }
          return
        }
        probe.batches = probe.buildBatches()
        probe.state = { entries: [], signature: "" }
        probe.fm._clearListing()
        probe.batchIndex = 0
        probe.phase = 2
        return
      }
      if (probe.phase === 2) {
        // One batch per turn, so binding updates and the deferred prune run
        // between batches exactly as they do over IPC.
        const begin = Date.now()
        probe.fm._mergeListing(probe.state, { entries: probe.batches[probe.batchIndex] },
          false, false)
        probe.samples.push(Date.now() - begin)
        if (probe.firstVisibleMs < 0 && probe.fm._viewModelRows.length > 0)
          probe.firstVisibleMs = Date.now() - begin
        probe.batchIndex += 1
        if (probe.batchIndex >= probe.batches.length) {
          probe.kv("listingRows", probe.fm.rows.length)
          probe.kv("listingModelRows", probe.fm._viewModelRows.length)
          probe.kv("listingBatches", probe.batches.length)
          probe.kv("listingFirstBatchMs", probe.samples.length > 0 ? probe.samples[0] : -1)
          probe.kv("listingBatchMedianMs", probe.median(probe.samples))
          probe.kv("listingTotalMs", probe.samples.reduce((a, b) => a + b, 0))
          probe.done()
        }
      }
    }
  }

  function done() {
    console.log("##DONE##")
    timer.stop()
  }
}
