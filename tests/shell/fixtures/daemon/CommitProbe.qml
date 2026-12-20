// CommitProbe: minimal vibranium settings client for latency measurement
//. One Process-based
// CommitQueue plus one manifest FileView, the production Settings.qml
// client in miniature: toggle through `vibranium settings transact`,
// then measure until the manifest-gated publication adopts the new
// revision. Sequential: the next toggle issues only after adoption.
//
// Env: VIBRANIUM_RUNTIME (else XDG_RUNTIME_DIR/vibranium), PROBE_KEY
// (default shell.wallpaper.enabled), PROBE_COUNT (default 100),
// VIBRANIUM_BIN (default vibranium from PATH).
import QtQuick
import Quickshell
import Quickshell.Io

Item {
  id: root
  width: 1
  height: 1

  readonly property string runtimeBase: {
    const rt = Quickshell.env("VIBRANIUM_RUNTIME")
    if (rt !== "" && rt !== null && rt !== undefined) return rt
    const xdg = Quickshell.env("XDG_RUNTIME_DIR")
    return (xdg !== null && xdg !== "" ? xdg : "") + "/vibranium"
  }
  readonly property string key: Quickshell.env("PROBE_KEY") || "shell.wallpaper.enabled"
  readonly property int target: parseInt(Quickshell.env("PROBE_COUNT") || "100", 10)
  readonly property string bin: Quickshell.env("VIBRANIUM_BIN") || "vibranium"

  property int adoptedRevision: -1
  property int issued: 0
  property bool inflight: false
  property int inflightBase: -1
  property double inflightT0: 0
  property bool done: false

  function finish(extra) {
    if (root.done) return
    root.done = true
    watch.stop()
    if (extra) console.log(extra)
    console.log("##DONE## issued=" + root.issued + " revision=" + root.adoptedRevision)
    Qt.quit()
  }

  function maybeToggle() {
    if (root.done || root.inflight || root.adoptedRevision < 0) return
    if (root.issued >= root.target) {
      root.finish("")
      return
    }
    root.issued++
    root.inflight = true
    root.inflightBase = root.adoptedRevision
    root.inflightT0 = Date.now()
    proc.stdinEnabled = true
    proc.command = [root.bin, "settings", "transact"]
    proc.running = true
  }

  function adoptFromManifest() {
    let m = null
    try { m = JSON.parse(manifestView.text()) } catch (e) { return }
    if (m === null || typeof m.revision !== "number") return
    pubView.failed = false
    pubView.path = ""
    pubView.path = root.runtimeBase + "/pub/settings.pub.json"
    if (pubView.failed) return
    let p = null
    try { p = JSON.parse(pubView.text()) } catch (e) { return }
    if (p === null || typeof p.revision !== "number") return
    if (p.revision !== m.revision) return // torn read: retry next change
    root.adoptedRevision = p.revision
    if (root.inflight && p.revision > root.inflightBase) {
      console.log("##LAT## " + (Date.now() - root.inflightT0))
      root.inflight = false
    }
    root.maybeToggle()
  }

  Process {
    id: proc
    stdinEnabled: false
    stdout: StdioCollector {}
    stderr: StdioCollector {}
    onStarted: {
      try {
        proc.write(JSON.stringify({
          expectedRevision: 0,
          ops: [{ op: "toggle", key: root.key }]
        }))
      } catch (e) { }
      proc.stdinEnabled = false
    }
    onExited: (code, status) => {
      if (code !== 0)
        root.finish("##ERR## transact exit=" + code + " " + String(proc.stderr.text || "").trim())
    }
  }

  FileView {
    id: manifestView
    path: root.runtimeBase + "/pub/manifest.json"
    watchChanges: true
    printErrors: false
    onFileChanged: manifestView.reload()
    onLoaded: root.adoptFromManifest()
  }

  FileView {
    id: pubView
    property bool failed: false
    blockLoading: true
    printErrors: false
    onLoadFailed: (error) => { pubView.failed = true }
  }

  Timer {
    id: watch
    interval: 120000
    repeat: false
    running: true
    onTriggered: root.finish("##TIMEOUT##")
  }
}
