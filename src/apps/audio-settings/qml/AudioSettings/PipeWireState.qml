pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// Standalone stand-in for the shell's PipeWireState read surface.
// Defaults come from the coordinator's descriptor snapshot
// (defaultSinkName/defaultSourceName); peak monitors have no
// plain-Qt host equivalent, so acquirePeaks answers null (rows
// already draw a null handle as a flat meter) and releasePeaks
// is a no-op. setDefaultSink/Source route through the
// coordinator like CoreAudio does.
QtObject {
  id: root

  readonly property bool graphReady: AudioSettingsBackend.observing === true
  readonly property var nodes: AudioNodes.nodes
  readonly property var sink: CoreAudio.sink
  readonly property var source: CoreAudio.source
  readonly property var sinkNode: CoreAudio.sink

  property int sinkChangeSeq: 0

  signal sinkNameChanged()

  function setDefaultSink(node) {
    return CoreAudio.setDefaultSink(node)
  }

  function setDefaultSource(node) {
    if (node === null || node === undefined) return false
    const ref = String(node.ref ?? "")
    if (ref === "")
      return false
    AudioSettingsBackend.request("setDefault",
      { ref: ref, isSink: false }, function() {}, function() {})
    return true
  }

  function acquirePeaks(owner, node) {
    void owner
    void node
    return null
  }

  function releasePeaks(handle) {
    void handle
  }
}
