pragma ComponentBehavior: Bound

import QtQml
import "MediaPlayerInfo.js" as Info

// Detailed-metadata prefetch for the Info panel. One request per file,
// superseded by the backend when the user moves on; the window tells it
// when the main decode has landed (readyGate) so metadata I/O never
// delays the first frame. Failed probes are not cached as answers:
// clearing the path key lets the next panel open ask again.
QtObject {
  id: root

  required property var backend
  required property string path
  required property bool readyGate

  property bool infoBusy: false
  property string infoError: ""
  property var infoData: null

  property string _infoPath: ""
  property int _seq: 0

  Component.onDestruction: {
    root._seq++
    root.backend?.release(root)
  }

  onReadyGateChanged: if (root.readyGate) root.refresh()
  onPathChanged: root.refresh()

  function refresh() {
    const path = root.path
    if (root._infoPath !== path) {
      root._seq++
      root._infoPath = ""
      root.infoError = ""
      root.infoData = null
      root.infoBusy = path !== ""
    }
    // Let the main decode and first frame go ahead of metadata I/O.
    if (path === "" || root._infoPath === path) return
    if (!root.readyGate) return
    if (root.backend === null || root.backend === undefined) {
      root.infoBusy = false
      root.infoError = "MediaInfo is unavailable"
      return
    }
    root._infoPath = path
    const seq = ++root._seq
    root.backend.request("probeFull",
      { path: path, replaceKey: "probeFull:" + path },
      function(result) {
        if (seq !== root._seq || root.path !== path) return
        const parsed = result !== null && result !== undefined
          ? Info.parse(String(result.json ?? "")) : null
        root.infoData = parsed
        root.infoError = parsed !== null ? "" : "No readable metadata"
        root.infoBusy = false
        if (parsed === null) root._infoPath = ""
      },
      function(error) {
        if (seq !== root._seq || root.path !== path) return
        root.infoData = null
        root.infoError = error?.code === "unavailable"
          ? "MediaInfo is not installed" : "Could not read file info"
        root.infoBusy = false
        root._infoPath = ""
      },
      null, root)
  }
}
