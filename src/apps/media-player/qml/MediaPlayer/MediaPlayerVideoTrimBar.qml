pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/math/Range.js" as Range

// The video trim lane. A click anywhere on the track is a seek; the range
// only changes when one of the two anchors is held. Scrolling over an anchor
// nudges it by a small step, which is the keyboard-less fine adjustment.
//
// The transport owns the trim bounds (`startValue`, `endValue`) and turns
// these requests into the window's trim state; no second range is stored here.
Item {
  id: root

  property real duration: 1
  property real startValue: 0
  property real endValue: 0
  property real position: 0
  property bool interactive: true
  readonly property real handleWidth: 9
  readonly property real startX: root._ratio(root.startValue) * root.width
  readonly property real endX: root._ratio(root.endValue) * root.width
  readonly property real playX: root._ratio(root.position) * root.width
  // Where the held point is, for the preview box above the bar.
  readonly property real activeX: root.dragging === "start" ? root.startX
    : root.dragging === "end" ? root.endX
    : root.dragging === "play" ? root.playX : root.startX
  property string dragging: ""
  property real hoverX: 0

  signal startRequested(real value)
  signal endRequested(real value)
  signal seekRequested(real value)
  signal seekByRequested(real ms)

  implicitHeight: 24
  opacity: root.interactive ? 1 : Ui.disabledOpacity
  Accessible.role: Accessible.Slider
  Accessible.name: "Trim range"

  function _ratio(value) {
    return Range.clamp01(root.duration > 0 ? value / root.duration : 0)
  }

  function _valueAt(x) {
    return Range.clamp01(x / Math.max(1, root.width)) * root.duration
  }

  // The anchors are the trim targets. Twelve pixels is a generous hand
  // target on a 9px handle without turning the whole track into one. The
  // playhead is a third, narrower grab: it scrubs, and only when no anchor
  // is closer, so a trim handle parked at the playhead keeps its own grab.
  function _anchorAt(x) {
    const ds = Math.abs(x - root.startX)
    const de = Math.abs(x - root.endX)
    if (ds <= 12 && ds <= de) return "start"
    if (de <= 12) return "end"
    if (Math.abs(x - root.playX) <= 12) return "play"
    return ""
  }

  // Anchors, painted over the track's ends. The start anchor is green and
  // the finish anchor red, so which edge is which stays legible at a glance;
  // both corners follow the shell's global rounding setting.
  Rectangle {
    x: Range.clamp(root.startX - width / 2, 0, root.width - width)
    y: (root.height - height) / 2
    width: root.handleWidth
    height: 20
    radius: RoundingPolicy.radius
    color: Ui.solid("green")
  }

  Rectangle {
    x: Range.clamp(root.endX - width / 2, 0, root.width - width)
    y: (root.height - height) / 2
    width: root.handleWidth
    height: 20
    radius: RoundingPolicy.radius
    color: Ui.solid("red")
  }

  MouseArea {
    id: ma

    anchors.fill: parent
    enabled: root.interactive
    hoverEnabled: true
    acceptedButtons: Qt.LeftButton
    cursorShape: root.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor

    onPressed: function(mouse) {
      if (mouse.button !== Qt.LeftButton) return
      root.dragging = root._anchorAt(mouse.x)
      // A press on the playhead takes the hand, and a press anywhere else
      // is the old click-to-seek. Both commit the same value; only the
      // drag that follows differs.
      if (root.dragging !== "start" && root.dragging !== "end")
        root.seekRequested(root._valueAt(mouse.x))
    }
    onPositionChanged: function(mouse) {
      root.hoverX = mouse.x
      if (root.dragging === "") return
      const value = root._valueAt(mouse.x)
      if (root.dragging === "play")
        root.seekRequested(value)
      else if (root.dragging === "start")
        root.startRequested(Math.min(root.endValue - 1, Math.max(0, value)))
      else
        root.endRequested(Math.max(root.startValue + 1,
          Math.min(root.duration, value)))
    }
    onReleased: root.dragging = ""
    onCanceled: root.dragging = ""
  }

  WheelHandler {
    id: trimWheel
    enabled: root.interactive
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onWheel: function(event) {
      const delta = event.angleDelta.y || event.angleDelta.x
      if (delta === 0) return
      const anchor = root._anchorAt(trimWheel.point.position.x)
      const step = 100 * (delta > 0 ? 1 : -1)
      if (anchor === "start")
        root.startRequested(Range.clamp(root.startValue + step,
          0, root.endValue - 1))
      else if (anchor === "end")
        root.endRequested(Range.clamp(root.endValue + step,
          root.startValue + 1, root.duration))
      else
        root.seekByRequested(5000 * delta / 120)
      event.accepted = true
    }
  }
}
