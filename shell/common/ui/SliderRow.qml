pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import "../math/Range.js" as Range

// A labelled slider row in the bar volume's idiom: name and readout on one
// line, a 6px rounded track below, and no handle. The whole track is the
// target, so a press glides to the point and a drag follows the pointer. The
// fill is the value; `bipolar` grows it from the neutral tick instead of from
// the left edge, which is what makes a -100%..100% adjustment read as a signed
// amount rather than a progress bar.
//
// Every pointer action writes through `moved()`, never by assigning `value`,
// so the owner keeps its binding and one instance serves every setting.
// Middle and right click reset the control; double click and the wheel keep
// their usual meanings.
Item {
  id: root

  property string label: ""
  property real value: 0
  property real from: 0
  property real to: 1
  property real step: 0.01
  property real resetValue: 0
  property bool bipolar: false
  property bool interactive: true
  // A one-tile-high variant for dense bars: the readout sits above the track
  // at the start instead of on a second line, and the whole row is 22px. The
  // slider vocabulary (track, fill, moved()) is unchanged.
  property bool compact: false
  // A track-only 22px lane for grids that own their readout in a separate
  // row. The track fills the lane like a swatch and the pointer target covers
  // it edge to edge.
  property bool trackOnly: false
  // Readout override. Empty falls back to displayScale + displaySuffix.
  property string valueText: ""
  property real displayScale: 1
  property string displaySuffix: ""
  property int displayDecimals: 0
  property bool signedDisplay: false

  signal moved(real value)

  // The label is also the reset affordance. Hovering the name itself
  // crossfades it into the underlined "Reset" action; the track and the
  // readout never summon it, so dragging or adjusting the value does not turn
  // the title into a button under the pointer. The track's own pointer area is
  // untouched, so dragging still starts where it always did. A titleless row
  // has no text to turn into "Reset", so it must not reserve a blank hit
  // target that still shows the action on hover; the track's own double-click
  // and middle-click reset remain available.
  readonly property bool hasResetLabel: root.label !== ""
  readonly property bool resetHovered: root.hasResetLabel && labelHover.hovered
    && root.interactive && !root.atReset
  property real resetMix: root.resetHovered ? 1 : 0
  Behavior on resetMix {
    enabled: MotionPolicy.enabled
    Glide {}
  }
  // A press is a jump; past the small travel threshold the row belongs to the
  // pointer and the fill tracks it directly. This is the volume lane's rule.
  property bool dragging: false
  property real pressX: 0

  property real ratio: root.to > root.from
    ? Range.clamp01((root.value - root.from) / (root.to - root.from)) : 0
  Behavior on ratio {
    enabled: !root.dragging && MotionPolicy.enabled
    Glide { duration: MotionPolicy.duration(Ui.normalMs) }
  }
  readonly property real resetRatio: root.to > root.from
    ? Range.clamp01((root.resetValue - root.from) / (root.to - root.from)) : 0
  readonly property bool atReset: Math.abs(root.value - root.resetValue) < root.step / 2
  function _readout() {
    const scaled = root.value * root.displayScale
    const text = scaled.toFixed(root.displayDecimals).replace(/^-(0(?:\.0+)?)$/, "$1")
    const plus = root.signedDisplay && Number(text) > 0 ? "+" : ""
    return plus + text + root.displaySuffix
  }

  readonly property string readout: root.valueText !== ""
    ? root.valueText : root._readout()

  implicitHeight: (root.compact || root.trackOnly) ? 22 : 42
  implicitWidth: 220
  activeFocusOnTab: root.interactive
  opacity: root.interactive ? 1 : Ui.disabledOpacity

  Item {
    id: labelHost

    anchors.left: parent.left
    anchors.top: parent.top
    visible: root.label !== "" && !root.compact
    width: Math.max(name.implicitWidth,
      root.hasResetLabel ? resetLabel.implicitWidth : 0)
    height: Math.max(name.implicitHeight, resetLabel.implicitHeight)

    Text {
      id: name

      anchors.left: parent.left
      anchors.top: parent.top
      text: root.label
      color: Ui.tint("foreground_0", 0.82)
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      opacity: 1 - root.resetMix
    }

    Text {
      id: resetLabel

      anchors.left: parent.left
      anchors.top: parent.top
      text: "Reset"
      visible: root.hasResetLabel
      color: Ui.solid("accent")
      font.pixelSize: Ui.fontM
      font.family: Ui.fontFamily
      font.weight: Font.DemiBold
      font.underline: true
      opacity: root.resetMix
    }

    MouseArea {
      anchors.fill: parent
      anchors.topMargin: -3
      anchors.bottomMargin: -3
      enabled: root.hasResetLabel && root.interactive && !root.atReset
      cursorShape: root.hasResetLabel && root.interactive && !root.atReset
        ? Qt.PointingHandCursor : Qt.ArrowCursor
      onClicked: root.reset()
    }

    // Hover is scoped to the title, not the whole 42px row: the track below
    // and the readout beside it are adjustment surfaces, not a Reset button.
    HoverHandler {
      id: labelHover
    }
  }

  Text {
    id: readout
    objectName: "sliderReadout"

    visible: !root.trackOnly
    anchors.right: parent.right
    anchors.top: parent.top
    width: root.compact ? parent.width : implicitWidth
    text: root.readout
    horizontalAlignment: root.compact ? Text.AlignLeft : Text.AlignRight
    color: root.atReset ? Ui.tint("foreground_0", 0.55) : Ui.solid("accent")
    font.pixelSize: root.compact ? Ui.fontS : Ui.fontM
    font.family: Ui.fontFamily
    font.weight: Font.DemiBold
  }

  // The track and fill use the bar's volume track vocabulary: a background_2
  // bed, accent fill and the rounding policy. There is no thumb on purpose;
  // the fill edge is the value and the whole row is the target.
  Rectangle {
    id: track
    objectName: "sliderTrack"

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: parent.top
    anchors.topMargin: root.trackOnly ? 0 : (root.compact ? 16 : 26)
    height: root.trackOnly ? root.height : (root.compact ? 4 : 8)
    radius: root.trackOnly ? RoundingPolicy.radius : (root.compact ? 2 : 4)
    color: Ui.solid("background_2")
  }

  Rectangle {
    id: fill

    readonly property real a: Math.min(root.bipolar ? root.resetRatio : 0, root.ratio)
    readonly property real b: Math.max(root.bipolar ? root.resetRatio : 0, root.ratio)

    x: track.x + track.width * a
    y: track.y
    width: Math.max(0, track.width * (b - a))
    height: track.height
    radius: RoundingPolicy.radius
    color: Ui.solid("accent")

  }

  // Neutral tick for a signed control: a 2px mark finds the resting point
  // without competing with the fill. It is the adjustment equivalent of the
  // volume slider's unity mark.
  Rectangle {
    visible: root.bipolar
    x: Math.round(track.x + track.width * root.resetRatio - width / 2)
    y: track.y - 2
    width: 2
    height: track.height + 4
    radius: 1
    color: Ui.tint("foreground_0", 0.55)
  }

  function _rounded(v) {
    const s = root.step > 0 ? root.step : 0.01
    const n = Math.round(v / s) * s
    return Range.clamp(n, Math.min(root.from, root.to), Math.max(root.from, root.to))
  }

  function _setValue(v) {
    if (!root.interactive) return
    const next = root._rounded(v)
    if (next === root.value) return
    root.moved(next)
  }

  function _setAt(x) {
    if (!root.interactive || track.width <= 0) return
    const r = Range.clamp01((x - track.x) / track.width)
    root._setValue(root.from + r * (root.to - root.from))
  }

  function reset() {
    if (!root.interactive) return
    root.moved(root.resetValue)
  }

  function _stepBy(delta) {
    root._setValue(root.value + delta)
  }

  MouseArea {
    id: ma

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: track.top
    anchors.bottom: parent.bottom
    anchors.topMargin: root.trackOnly
      ? -Math.round((root.height - track.height) / 2)
      : (root.compact ? -4 : -10)
    anchors.bottomMargin: root.trackOnly
      ? -Math.round((root.height - track.height) / 2) : -2
    hoverEnabled: true
    enabled: root.interactive
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
    cursorShape: root.interactive ? Qt.PointingHandCursor : Qt.ArrowCursor

    onPressed: function(mouse) {
      if (mouse.button !== Qt.LeftButton) return
      root.forceActiveFocus()
      root.dragging = false
      root.pressX = mouse.x
      root._setAt(mouse.x)
    }
    onPositionChanged: function(mouse) {
      if (!(mouse.buttons & Qt.LeftButton)) return
      if (!root.dragging && Math.abs(mouse.x - root.pressX) > 6)
        root.dragging = true
      if (root.dragging) root._setAt(mouse.x)
    }
    onReleased: function(mouse) {
      if (mouse.button === Qt.LeftButton && root.dragging) root._setAt(mouse.x)
      root.dragging = false
    }
    onCanceled: root.dragging = false
    // Middle and right click reset through the normal `moved()` path, so the
    // owner writes the neutral value like any other change.
    onClicked: function(mouse) {
      if (mouse.button !== Qt.LeftButton) root.reset()
    }
    onDoubleClicked: function(mouse) {
      if (mouse.button === Qt.LeftButton) root.reset()
    }
  }

  WheelHandler {
    enabled: root.interactive
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
    onWheel: function(event) {
      if (event.angleDelta.y === 0) return
      root._stepBy(event.angleDelta.y > 0 ? root.step : -root.step)
    }
  }

  Keys.onPressed: function(event) {
    if (!root.interactive) return
    const page = root.step * 10
    if (event.key === Qt.Key_Left || event.key === Qt.Key_Down) {
      event.accepted = true
      root._stepBy(-root.step)
      return
    }
    if (event.key === Qt.Key_Right || event.key === Qt.Key_Up) {
      event.accepted = true
      root._stepBy(root.step)
      return
    }
    if (event.key === Qt.Key_PageDown) {
      event.accepted = true
      root._stepBy(-page)
      return
    }
    if (event.key === Qt.Key_PageUp) {
      event.accepted = true
      root._stepBy(page)
      return
    }
    if (event.key === Qt.Key_Home) {
      event.accepted = true
      root._setValue(Math.min(root.from, root.to))
      return
    }
    if (event.key === Qt.Key_End) {
      event.accepted = true
      root._setValue(Math.max(root.from, root.to))
    }
  }

  Accessible.role: Accessible.Slider
  Accessible.name: root.label
  Accessible.description: root.readout
  Accessible.onIncreaseAction: root._stepBy(root.step)
  Accessible.onDecreaseAction: root._stepBy(-root.step)
}
