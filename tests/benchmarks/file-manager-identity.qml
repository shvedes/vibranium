// Bench: mutation-argument preparation for a directory-sized selection.
//
// The window indexes raw path keys and exact display paths when it adopts a
// listing. This measures the work a mutation does per selected value: the
// indexed lookup plus the object it builds. A reintroduced per-value row scan
// shows up here as a multi-second result for the 10 000-row fixture.
//
// Run through file-manager-identity.sh; it prints ##KV## lines and ##DONE##.
import QtQuick
import Quickshell
import qs.features.apps.fileManager
import qs.common

Item {
  id: probe
  width: 1180
  height: 760

  readonly property int count: 10000
  readonly property int samples: 10
  readonly property int batch: 5
  property var fm: null
  property int phase: 0
  property int tick: 0
  property var rows: []
  property var paths: []
  property var keys: []

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value))
  }

  function base64url(text) {
    return Qt.btoa(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "")
  }

  function mean(values) {
    let total = 0
    for (let i = 0; i < values.length; i++) total += values[i]
    return values.length === 0 ? 0 : total / values.length
  }

  function done() {
    console.log("##DONE##")
    timer.stop()
  }

  // Each repetition copies the caller's array, exactly as a real request does.
  // A Date.now() sample covers `batch` preparations so a sub-millisecond pass
  // still reports a fractional duration instead of zero.
  function measure(label, values) {
    const coldBegin = Date.now()
    probe.fm._prepareArgs({ paths: values.slice() })
    probe.kv(label + "ColdMs", Date.now() - coldBegin)
    const times = []
    for (let s = 0; s < probe.samples; s++) {
      const begin = Date.now()
      let prepared = null
      for (let b = 0; b < probe.batch; b++)
        prepared = probe.fm._prepareArgs({ paths: values.slice() })
      times.push((Date.now() - begin) / probe.batch)
      if (s === probe.samples - 1)
        probe.kv(label + "Keyed", prepared.paths.every(value =>
          typeof value === "object" && String(value.pathKey).length > 0))
    }
    probe.kv(label + "MeanMs", probe.mean(times).toFixed(2))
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
        const rows = []
        for (let i = 0; i < probe.count; i++) {
          const path = "/bench/item" + i + ".txt"
          rows.push({ path: path, pathKey: probe.base64url(path),
            name: "item" + i + ".txt", mime: "text/plain", kind: "document" })
        }
        probe.fm._rememberRows(rows)
        probe.rows = rows
        probe.paths = rows.map(row => String(row.path))
        probe.keys = rows.map(row => String(row.pathKey))
        probe.phase = 2
        return
      }
      if (probe.phase === 2) {
        probe.kv("identityRows", probe.count)
        probe.measure("keyedIdentity", probe.keys)
        probe.measure("pathIdentity", probe.paths)
        const begin = Date.now()
        for (let r = 0; r < probe.batch * 4; r++) {
          for (let i = 0; i < probe.count; i++) probe.fm._identityArg(probe.rows[i])
        }
        probe.kv("entryIdentityMeanMs",
          ((Date.now() - begin) / (probe.batch * 4)).toFixed(2))
        probe.done()
      }
    }
  }
}
