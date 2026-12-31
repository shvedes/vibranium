pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/math/Range.js" as Range

// The video seek lane. The pointer owns the playhead during a drag: a click
// or release commits immediately, while a held pointer queues the latest
// target behind the decoder's paused-seek frame (`waitingForFrame`). The fill
// follows `requestedRatio` until playback catches up, so scrubbing never
// appears to snap back to the old position.
//
// Playback state, trim bounds and source lifetime are owned by VideoPlayback;
// this bar reports actions as signals and exposes its live hover/pressed facts
// so the transport's preview and auto-hide can read them without copying state.
Item {
  id: root

  property real position: 0
  property real duration: 1
  property real bufferProgress: 0
  property real trimReveal: 0
  property real trimStart: 0
  property real trimEnd: 0
  property bool interactive: true
  property bool waitingForFrame: false
  property real controlsReveal: 1
  readonly property real progress: root.duration > 0
    ? Range.clamp01(root.position / root.duration) : 0
  readonly property real shownRatio: root.pressed || root.settling
    ? root.requestedRatio : root.progress
  // Qt exposes a fill fraction, not a buffered time range. Treat the filled
  // part as extending from the playhead to the end; for a local file the
  // backend reports 1, which is exactly the YouTube-style filled remainder.
  readonly property real bufferedRatio: {
    const filled = Number.isFinite(root.bufferProgress)
      ? Range.clamp01(root.bufferProgress) : 0
    return Math.min(1, root.shownRatio + (1 - root.shownRatio) * filled)
  }
  property real requestedRatio: 0
  property int lastSeekPosition: -1
  property real hoverX: 0
  property bool settling: false
  readonly property bool pressed: ma.pressed
  readonly property bool hovered: ma.containsMouse && root.interactive
  // A bar that slides up under a resting pointer is hovered before the
  // pointer moves, so a preview keyed on hover alone flashes a frame during
  // the reveal. The preview waits for a real motion event once the controls
  // are fully open.
  property bool pointerMoved: false
  readonly property bool busy: root.pressed || root.settling
  readonly property real hoverRatio: root.ratioAt(root.hoverX)

  signal seekRequested(real position)
  signal timelineWarm(real ms)
  // Called by VideoPlayback on source changes so queued seeks cannot outlive
  // the file they were issued for.
  function reset() {
    scrubTick.stop()
    seekSettle.stop()
    root.settling = false
  }

  implicitHeight: 30
  opacity: root.interactive ? 1 : Ui.disabledOpacity

  onControlsRevealChanged: {
    if (root.controlsReveal < 0.999) root.pointerMoved = false
  }
  onInteractiveChanged: {
    if (root.interactive) return
    root.pointerMoved = false
    scrubTick.stop()
  }
  onWaitingForFrameChanged: {
    if (!root.waitingForFrame && root.pressed && root.interactive
        && !scrubTick.running
        && Math.round(root.requestedRatio * root.duration) !== root.lastSeekPosition)
      scrubTick.start()
  }

  function ratioAt(x) {
    return Range.clamp01(root.width > 0 ? x / root.width : 0)
  }

  function _seekLatest() {
    const target = Math.round(root.requestedRatio * root.duration)
    if (target === root.lastSeekPosition) return
    root.lastSeekPosition = target
    root.seekRequested(target)
  }

  function _commit(ratio) {
    scrubTick.stop()
    root.requestedRatio = ratio
    root.settling = Math.abs(root.position - ratio * root.duration) > 1
    if (root.settling) seekSettle.restart()
    root._seekLatest()
  }

  onProgressChanged: {
    if (!root.settling
        || Math.abs(root.position - root.requestedRatio * root.duration) > 1) return
    root.settling = false
    seekSettle.stop()
  }
  onDurationChanged: {
    seekSettle.stop()
    root.settling = false
  }

  Timer {
    id: seekSettle
    interval: 150
    onTriggered: root.settling = false
  }

  Timer {
    id: scrubTick
    interval: 32
    onTriggered: if (root.pressed && root.interactive && !root.waitingForFrame)
      root._seekLatest()
  }

  Rectangle {
    id: track

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.verticalCenter: parent.verticalCenter
    height: 10
    radius: RoundingPolicy.radius
    color: Ui.solid("background_2")

    // The buffered remainder sits a step above the empty track, under the
    // played accent, so the lane reads like a video site's three tones.
    Rectangle {
      visible: root.duration > 0 && root.bufferedRatio > root.shownRatio + 0.0005
      x: root.shownRatio * parent.width
      width: Math.max(0, root.bufferedRatio - root.shownRatio) * parent.width
      height: parent.height
      radius: parent.radius
      color: Ui.solid("background_3")
    }

    Rectangle {
      readonly property real startRatio: root.trimReveal
        * Range.clamp01(root.trimStart / Math.max(1, root.duration))
      readonly property real endRatio: (1 - root.trimReveal) * root.shownRatio
        + root.trimReveal * Range.clamp01(root.trimEnd / Math.max(1, root.duration))
      x: startRatio * parent.width
      width: Math.max(0, endRatio - startRatio) * parent.width
      height: parent.height
      radius: parent.radius
      color: Ui.solid("accent")
    }

    // The playhead is the equalizer band's terminator turned upright: a
    // simple 2px line at the value edge, brighter than the fill, so the
    // exact second is legible without a thumb this bar never had.
    Rectangle {
      width: 2
      height: parent.height + 10
      y: (parent.height - height) / 2
      x: Range.clamp(root.shownRatio * parent.width - width / 2,
        0, parent.width - width)
      radius: 1
      color: Ui.solid("foreground_0")
    }
  }

  MouseArea {
    id: ma

    anchors.fill: parent
    enabled: root.interactive
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton
    cursorShape: root.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor

    // A bar that slides under a resting pointer has no move event to seed
    // the preview; the entry point is the pointer's own position.
    onEntered: root.hoverX = ma.mouseX
    onContainsMouseChanged: {
      if (ma.containsMouse)
        root.timelineWarm(root.ratioAt(ma.mouseX) * root.duration)
    }
    onExited: root.pointerMoved = false
    onPressed: function(mouse) {
      root.requestedRatio = root.ratioAt(mouse.x)
      root.settling = false
      seekSettle.stop()
      root.lastSeekPosition = -1
      root._seekLatest()
    }
    onPositionChanged: function(mouse) {
      root.hoverX = mouse.x
      if (root.controlsReveal >= 0.999) root.pointerMoved = true
      if (!(mouse.buttons & Qt.LeftButton)) return
      root.requestedRatio = root.ratioAt(mouse.x)
      if (!root.waitingForFrame && !scrubTick.running) scrubTick.start()
    }
    onReleased: mouse => root._commit(root.ratioAt(mouse.x))
    onCanceled: scrubTick.stop()
  }

  Accessible.role: Accessible.Slider
  Accessible.name: "Playback position"
}
