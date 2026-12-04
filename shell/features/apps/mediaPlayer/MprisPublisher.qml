pragma ComponentBehavior: Bound

import QtQuick
import Quickshell.Io

Item {
  id: root

  required property bool active
  required property var stateSnapshot
  required property real positionMs
  signal commandReceived(string action, real value)

  property bool processReady: false

  // `processReady` belongs to the live process, not to the last one. A
  // disabled publisher has no stdin to accept a snapshot even if its exit has
  // not been observed yet.
  onActiveChanged: {
    if (!root.active) root.processReady = false
  }

  function publish() {
    if (!root.active || !root.processReady) return
    const positionMs = Number(root.positionMs)
    const sample = Object.assign({}, root.stateSnapshot, {
      // MPRIS Position and mpris:length are unsigned microseconds. A loader
      // that has not published its clock yet reports a negative, NaN or
      // infinite position; JSON would turn the non-finite forms into null and
      // the publisher would then add null to a number.
      position: Number.isFinite(positionMs) && positionMs > 0
        ? Math.round(positionMs * 1000) : 0
    })
    publisher.write(JSON.stringify(sample) + "\n")
  }

  onStateSnapshotChanged: Qt.callLater(root.publish)

  // Coarse clock samples correct drift without a D-Bus signal per frame.
  // The publisher extrapolates Position and signals a real discontinuity.
  Timer {
    running: root.active && root.processReady && root.stateSnapshot.status === "Playing"
    interval: 1000
    repeat: true
    onTriggered: root.publish()
  }

  Process {
    id: publisher
    command: ["python3", decodeURIComponent(Qt.resolvedUrl("mpris-publisher.py").toString().slice("file://".length))]
    running: root.active
    stdinEnabled: true
    onExited: root.processReady = false
    stdout: SplitParser {
      onRead: function(line) {
        let message
        try {
          message = JSON.parse(line)
        } catch (error) {
          return
        }
        if (message.action === "ready") {
          root.processReady = true
          root.publish()
        } else if (root.active) {
          root.commandReceived(message.action, Number(message.value ?? 0))
        }
      }
    }
  }
}
