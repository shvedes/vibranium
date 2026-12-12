// Probe: picker latency per directory size against the real native
// backend. For each fixture dir it records ask->first-rows and
// ask->settled wall times from QML's point of view (10 ms poll), then
// holds a large directory open so the suite can sample PSS of the
// Quickshell process and its vb-file-manager child while the picker
// is presented. VB_PICKER_PERF_ROOT holds d<N> dirs; VB_PICKER_PERF_SIZES
// is a space-separated subset (default all).
import QtQuick
import Quickshell
import qs.features.pickers.filePicker
import qs.common

Item {
  id: probe

  width: 1180
  height: 760
  readonly property string rootDir: String(Quickshell.env("VB_PICKER_PERF_ROOT") ?? "")
  property var win: null
  property var winHost: null
  property var sizes: []
  property int sizeIndex: 0
  property double tAsk: 0
  property double tFirst: -1
  property double tVisible: -1
  property int ticks: 0
  property bool holding: false
  property bool filterDone: false

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function done() {
    console.log("##DONE##")
    stateTimer.stop()
    holdTimer.stop()
  }

  Component {
    id: winComp
    FilePickerHost {}
  }

  Component.onCompleted: {
    MotionPolicy.debugForceOn = true
    try {
      probe.winHost = winComp.createObject(probe, {})
      const wanted = String(Quickshell.env("VB_PICKER_PERF_SIZES") ?? "100 1000 10000 100000")
      probe.sizes = wanted.split(" ").filter(function(s) { return s !== "" })
      probe.kv("constructed", probe.winHost !== null)
      probe.nextSize()
    } catch (e) {
      probe.kv("probe.error", "construct: " + e)
      probe.done()
      return
    }
    stateTimer.start()
  }

  function nextSize() {
    if (probe.sizeIndex >= probe.sizes.length && !probe.filterDone) {
      // Portal filter change on the largest fixture: server-side
      // filtering should settle a correct first page directly.
      probe.filterDone = true
      probe.tAsk = Date.now()
      probe.tFirst = -1
    probe.tVisible = -1
      probe.tVisible = -1
      FilePicker._portalLine(JSON.stringify({
        type: "request", id: 55, method: "OpenFile", appId: "org.example.Perf",
        parentWindow: "", title: "Perf filter", acceptLabel: "_Open",
        modal: true, multiple: false, directory: false,
        currentFolder: probe.rootDir + "/d100000", currentName: "",
        filters: [{ name: "Text", patterns: [{ type: 0, pattern: "*.txt" }] }],
        currentFilterIndex: 0, choices: [], files: []
      }))
      return
    }
    if (probe.sizeIndex >= probe.sizes.length) {
      // Hold phase: a large directory stays open for PSS sampling.
      probe.holding = true
      probe.tAsk = Date.now()
      probe.tFirst = -1
    probe.tVisible = -1
      probe.tVisible = -1
      FilePicker.ask({ mode: "open", path: probe.rootDir + "/d10000" }, "probe")
      return
    }
    probe.holding = false
    probe.tAsk = Date.now()
    probe.tFirst = -1
    probe.tVisible = -1
    const size = probe.sizes[probe.sizeIndex]
    FilePicker.ask({ mode: "open", path: probe.rootDir + "/d" + size }, "probe")
  }

  Timer {
    id: stateTimer
    interval: 10
    repeat: true
    running: false

    onTriggered: {
      // The surface unloads its content on close: always re-read the
      // live tree instead of caching a destroyed instance.
      try {
        probe.win = probe.winHost !== null ? (probe.winHost.pickerWindow ?? null) : null
      } catch (e) {
        probe.win = null
      }
      const win = probe.win
      try {
        if (!win) return
        if (++probe.ticks > 6000) {
          probe.kv("probe.error", "timeout")
          probe.done()
          return
        }
        if (probe.tVisible < 0 && win.window !== null && win.window !== undefined
            && win.window.visible)
          probe.tVisible = Date.now() - probe.tAsk
        if (win.rows.length > 0 && probe.tFirst < 0)
          probe.tFirst = Date.now() - probe.tAsk
        if (win.loading || win._streamRows !== null || win._page.loading) return
        if (FilePicker.current === null) return
        const now = Date.now()
        if (probe.holding) {
          probe.kv("holdReady", 1)
          probe.kv("holdFirst", probe.tFirst)
          probe.kv("holdVisible", probe.tVisible)
          probe.kv("holdComplete", now - probe.tAsk)
          stateTimer.stop()
          holdTimer.start()
          return
        }
        if (probe.filterDone && probe.sizeIndex >= probe.sizes.length && !probe.holding) {
          probe.kv("filterFirst", probe.tFirst)
          probe.kv("filterVisible", probe.tVisible)
          probe.kv("filterComplete", now - probe.tAsk)
          probe.kv("filterRows", win.rows.length)
          FilePicker.dismiss()
          probe.nextSize()
          return
        }
        const size = probe.sizes[probe.sizeIndex]
        probe.kv("first_" + size, probe.tFirst)
        probe.kv("visible_" + size, probe.tVisible)
        probe.kv("complete_" + size, now - probe.tAsk)
        probe.kv("rows_" + size, win.rows.length)
        probe.sizeIndex++
        FilePicker.dismiss()
        probe.nextSize()
      } catch (e) {
        probe.kv("probe.error", "" + e)
        probe.kv("probe.errorPhase", probe.sizeIndex)
        probe.done()
      }
    }
  }

  Timer {
    id: holdTimer
    interval: 8000
    onTriggered: {
      FilePicker.dismiss()
      // Give the teardown a moment to stop the backend session.
      releaseTimer.start()
    }
  }

  Timer {
    id: releaseTimer
    interval: 600
    onTriggered: {
      probe.kv("released", FilePicker.current === null ? 1 : 0)
      probe.done()
    }
  }
}
