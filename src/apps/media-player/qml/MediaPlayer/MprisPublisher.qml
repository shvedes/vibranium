pragma ComponentBehavior: Bound

import QtQuick

// MPRIS bridge to the native backend. The Qt Multimedia player in
// VideoPlayback remains the sole authority on playback state; this item
// forwards its snapshots to the backend's derived QtDBus publisher
// (which owns extrapolation, deduplication and Seeked semantics) and
// returns D-Bus commands as signals into the same handler the Python
// publisher fed. No state machine lives here by design.
Item {
  id: root

  required property bool active
  required property var stateSnapshot
  required property real positionMs
  property var backend: null
  signal commandReceived(string action, real value)

  function publish() {
    if (!root.active || root.backend === null || root.backend === undefined
        || !root.backend.acceptingRequests) return
    const positionMs = Number(root.positionMs)
    const snapshot = Object.assign({}, root.stateSnapshot, {
      // MPRIS Position and mpris:length are unsigned microseconds. A loader
      // that has not published its clock yet reports a negative, NaN or
      // infinite position; clamp here so the backend only ever sees
      // finite non-negative integers.
      position: Number.isFinite(positionMs) && positionMs > 0
        ? Math.round(positionMs * 1000) : 0,
      duration: Number.isFinite(Number(root.stateSnapshot?.duration))
        && Number(root.stateSnapshot.duration) > 0
        ? Math.round(Number(root.stateSnapshot.duration)) : 0
    })
    root.backend.publishMpris(snapshot)
  }

  onStateSnapshotChanged: Qt.callLater(root.publish)
  onBackendChanged: root.publish()

  // Coarse clock samples correct drift without a D-Bus signal per frame.
  // The backend extrapolates Position between samples.
  Timer {
    running: root.active && root.stateSnapshot?.status === "Playing"
    interval: 1000
    repeat: true
    onTriggered: root.publish()
  }

  Connections {
    target: root.backend
    function onMprisCommand(action, value) {
      if (root.active) root.commandReceived(action, value)
    }
    function onReadyChanged() {
      if (root.backend?.ready) root.publish()
    }
  }
}
