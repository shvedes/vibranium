// Probe: the QS clipboard overlay singleton and panel construct
// offscreen, the proxy mirrors the stand-in service's row stream (full
// sync, then a delta that reuses unchanged entries), the copy bridge and
// preview requests travel over the socket, and the panel-facing state
// (visibility, query, pinned mode) drives the documented transitions.
// Prints ##KV## records, ends with ##DONE##.
import QtQuick
import Quickshell
import qs.features.clipboard

Item {
  id: probe

  property int threw: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + value)
  }

  function step(label, fn) {
    try { fn() } catch (e) { probe.threw++; kv(label + ".error", String(e)) }
  }

  Component.onCompleted: {
    kv("probe.error", "none")
    step("initial", () => {
      kv("visible0", Clipboard.visible)
      kv("open0", Clipboard.open)
      kv("singletonType", typeof Clipboard)
    })
    pollTimer.start()
  }

  Timer {
    id: pollTimer
    interval: 200
    repeat: true
    property int waited: 0
    onTriggered: {
      waited++
      if (Clipboard.history.length >= 4 || waited > 25) {
        stop()
        runChecks()
      }
    }
  }

  function runChecks() {
    step("mirror", () => {
      kv("historyCount", Clipboard.history.length)
      kv("pinnedCount", Clipboard.pinnedCount)
      kv("normalCount", Clipboard.normalCount)
      kv("firstType", Clipboard.history.length > 0 ? Clipboard.history[0].type : "none")
      kv("firstPinned", Clipboard.history.length > 0 ? Clipboard.history[0].pinned : "none")
      kv("filteredCount", Clipboard.filtered.length)
      kv("matchedCount", Clipboard.matchedCount)
    })
    step("panelstate", () => {
      Clipboard.showPanel()
      kv("visibleAfterShow", Clipboard.visible)
      kv("openAfterShow", Clipboard.open)
      Clipboard.submit("needle")
      kv("filteredAfterSubmit", Clipboard.filtered.length)
      kv("queryAfterSubmit", Clipboard.query)
      const consumed = Clipboard.clearQuery()
      kv("clearQueryConsumed", consumed)
      kv("filteredAfterClear", Clipboard.filtered.length)
      Clipboard.enterPinned("")
      kv("showPinnedAfterEnter", Clipboard.showPinned)
      kv("filteredPinned", Clipboard.filtered.length)
      Clipboard.exitPinned()
      kv("showPinnedAfterExit", Clipboard.showPinned)
      Clipboard.hidePanel()
      kv("visibleAfterHide", Clipboard.visible)
    })
    step("copy", () => {
      streamTimer.keep = Clipboard.history.length > 1 ? Clipboard.history[1] : null
      const verdict = Clipboard.writePublicText("\u2713")
      kv("copyAccepted", verdict.ok === true && verdict.data.state === "accepted")
    })
    streamTimer.start()
  }

  function entryById(id) {
    for (let i = 0; i < Clipboard.history.length; i++)
      if (Clipboard.history[i].id === id) return Clipboard.history[i]
    return null
  }

  // Advances on observed state: the delta landing, then the preview
  // arriving; the tick count only bounds a stand-in that never answers.
  Timer {
    id: streamTimer
    interval: 50
    repeat: true
    property var keep: null
    property int phase: 0
    property int ticks: 0
    onTriggered: {
      ticks++
      if (phase === 0 && (Clipboard.history.length === 6 || ticks > 100)) {
        step("delta", () => {
          kv("historyAfterDelta", Clipboard.history.length)
          kv("secondIdAfterDelta", Clipboard.history.length > 1 ? Clipboard.history[1].id : -1)
          const kept = probe.entryById(12)
          kv("reusedEntry", kept !== null && kept === streamTimer.keep)
          kv("reusedRaw", kept !== null ? kept.raw : "none")
          const file = probe.entryById(16)
          kv("fileSizeAfterDelta", file !== null ? file.fileSize : "none")
          if (file !== null) Clipboard.requestPreviewData(16, file)
        })
        phase = 1
        ticks = 0
      } else if (phase === 1) {
        const pd = Clipboard.previewData[16]
        if ((pd !== undefined && pd.kind === "textfile") || ticks > 100) {
          step("preview", () => {
            kv("previewKind", pd ? pd.kind : "none")
            kv("previewTag", pd && pd.tag ? pd.tag : "none")
            Clipboard.requestPreviewData(16, probe.entryById(16))
          })
          phase = 2
          ticks = 0
        }
      } else if (phase === 2 && ticks >= 8) {
        // The `same` answer has no observable edge of its own: the held
        // payload must simply survive it.
        step("same", () => {
          const pd = Clipboard.previewData[16]
          kv("previewAfterSame", pd ? pd.content : "none")
          kv("streaming", Clipboard.streaming)
        })
        stop()
        step("panel", () => {
          panelLoader.active = true
        })
        finishTimer.start()
      }
    }
  }

  Timer {
    id: finishTimer
    interval: 400
    repeat: false
    onTriggered: {
      step("panelcheck", () => {
        kv("panelStatus", panelLoader.status)
        kv("panelItem", panelLoader.item !== null)
        kv("panelsAttached", Clipboard._panels.length)
      })
      kv("probe.threw", probe.threw)
      console.log("##DONE##")
    }
  }

  Loader {
    id: panelLoader
    active: false
    sourceComponent: panelComp
  }

  Component {
    id: panelComp
    ClipboardPanel { }
  }
}
