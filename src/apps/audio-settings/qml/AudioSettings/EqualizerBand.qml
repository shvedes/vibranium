pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/math/Range.js" as Range

// One band of the mixer's graphic equalizer: a vertical fader on a symmetric
// scale around 0 dB.
//
// The track is drawn here rather than with the shared ProgressBar because that
// bar fills from one end. An equalizer band grows UP from the centre for a
// boost and DOWN from it for a cut, and the centre is the value that has to
// stay put on screen: the one line the eye compares the whole ladder against.
//
// The house idiom is kept around it: an accent fill, no thumb, the whole column
// as the target, and a wheel or key step that lands on the same ladder as the
// pointer. The bar itself is wide - most of the column, not a hairline down its
// middle - while the hit area stays the full column. The cap is not a thumb: it
// is 2px of the value's own edge, so the exact position of a band that is
// nearly flat is readable without a handle to aim at.
Item {
  id: band

  // Defaulted rather than required: a band with no wiring is a flat band, which
  // is the safe reading, and the type then constructs on its own for the
  // construction suite.
  property real gain: 0
  // Whether this is the band the header is editing: the pointer's preview or
  // the band an explicit gesture selected. The tab owns the choice; this file
  // only paints it.
  property bool active: false
  // Whether a click, drag or other explicit gesture chose this band. Stronger
  // than `active`, which hover may move: the peak keeps the selected color
  // while the pointer edits the header, and while the drag is in flight.
  property bool selected: false
  // True only after a press has crossed the drag threshold and until the
  // pointer is released or the gesture is cancelled.
  property bool dragging: false
  // Whether this band was already the explicit selection when the current
  // press began. A click on a newly selected band arms the gesture only; the
  // next click is the one that writes a value. Captured before `activated`
  // raises the selection signal, because that signal selects this band.
  property bool pressSelected: false
  // Pointer presence is published for the tab's field readout; hover elevates
  // the track, while the peak is reserved for the selected and live-drag
  // states.
  readonly property bool hovered: lane.containsMouse
  // The band's centre, named for a screen reader. The plot prints the short
  // label below the fader; this is the long form.
  property string frequencyLabel: ""
  property real minimum: -24
  property real maximum: 24
  property real step: 0.5
  // The air the cap needs at either end: the cap is 2px tall and must be fully
  // visible at full boost and full cut rather than clipped by the item's edge.
  readonly property real inset: 5

  signal moved(real value)
  signal activated()
  signal resetRequested()
  // Left/right move the keyboard focus along the ladder rather than changing
  // this band's value. The tab owns the ladder and the focus target, so the
  // band reports the intent instead of picking a sibling itself.
  signal nextRequested()
  signal previousRequested()
  // Escape, or a right-click on the already selected bar, drops the explicit
  // choice. The tab owns the indices, so the gesture asks rather than clearing
  // a local copy.
  signal deselectRequested()

  readonly property real trackLength: Math.max(0, band.height - 2 * band.inset)
  readonly property real centreY: band.inset + band.trackLength / 2
  // The visible bar, not the hit area. At the mixer's 1280 default a 32-band
  // column is about 37px, so the bar is about 24px; the 1240 floor still leaves
  // room for a 22px bar. The 28px ceiling keeps a broad window from turning the
  // ladder into a wall of blocks.
  readonly property real barWidth: Math.max(8, Math.min(28, Math.round(band.width * 0.65)))
  readonly property real capWidth: Math.max(band.barWidth,
    Math.min(band.barWidth + 6, Math.round(band.width - 2)))
  // The value the fill is DRAWN at. The pointer writes the target; this number
  // eases to it for both a click and a drag. Keeping the tween on during a
  // drag is what makes continuous pointer motion read as a slide rather than
  // one step per position event.
  property real shownGain: band.gain
  property real pressY: 0
  readonly property real ratio: band.maximum > band.minimum
    ? Range.clamp01((band.shownGain - band.minimum) / (band.maximum - band.minimum))
    : 0.5
  readonly property real valueY: band.inset + band.trackLength * (1 - band.ratio)

  Behavior on shownGain {
    enabled: MotionPolicy.enabled
    // Same shared OutCubic Glide, just the fast clock: a click has already
    // landed under the pointer, and the drag retargets this tween on each
    // position event so the fill slides with the gesture instead of stepping.
    Glide { ms: Ui.fastMs }
  }
  // Both edges of the fill are rounded to whole pixels BEFORE the rectangle is
  // sized. Rounding the y and the HEIGHT independently let the 0 dB end drift
  // by a pixel on alternating steps, which read as the whole bar's base
  // hopping while the wheel moved one band. Anchoring both ends keeps the
  // centre still and lets only the value edge move.
  readonly property real baseY: Math.round(band.centreY)
  readonly property real valueEdgeY: Math.round(band.valueY)

  implicitWidth: 18
  implicitHeight: 160
  // A disabled band is not part of the tab order and cannot be stepped by a
  // keyboard, wheel or accessibility action. The tab disables the ladder while
  // the equalizer is off, where only the power switch is actionable.
  activeFocusOnTab: band.enabled

  function _gainAt(y) {
    if (!(band.trackLength > 0)) return 0
    const r = Range.clamp01((y - band.inset) / band.trackLength)
    return band.minimum + (1 - r) * (band.maximum - band.minimum)
  }

  function _stepBy(delta) {
    if (!band.enabled) return
    band.moved(Range.clamp(band.gain + delta, band.minimum, band.maximum))
  }

  function _deselect() {
    // Drop the keyboard too: a bar that keeps focus after Escape would re-arm
    // the next arrow key on a band the user just dismissed.
    if (band.activeFocus) band.focus = false
    band.deselectRequested()
  }

  Rectangle {
    id: track

    anchors.horizontalCenter: parent.horizontalCenter
    y: band.inset
    width: band.barWidth
    height: band.trackLength
    radius: RoundingPolicy.radius
    // Hover, the band the header is previewing, and the band an explicit
    // gesture selected all elevate the track one background step. The fill and
    // the peak keep their own colors: the bar's surface, not its peak, is what
    // responds. Instant rather than tweened: the hover follows the pointer, and
    // a fade on a surface under a moving cursor reads as the bar lagging behind
    // it.
    color: band.hovered || band.active || band.selected
      ? Ui.solid("background_3") : Ui.solid("background_2")
  }

  // Boost and cut are one fill in opposite directions from the centre, not two
  // colors: a curve is read as a shape, and a second hue would make the side of
  // zero a category instead of a direction. The base is the fixed centre edge;
  // only the value edge moves, so 0 dB cannot jump between steps.
  //
  // The fill is one clipped rounded rectangle: the centre edge keeps the
  // policy's curve, while the value edge is cut square by the clip. The shape
  // therefore has no second overlay - a tip overlay repainted the translucent
  // accent and made the peak brighter - and no Shape path to rasterize the
  // curve into visibly stepped edges.
  Item {
    id: fill

    readonly property real corner: Math.max(0, Math.min(RoundingPolicy.radius,
      width / 2, height / 2))

    anchors.horizontalCenter: parent.horizontalCenter
    width: band.barWidth
    y: Math.min(band.baseY, band.valueEdgeY)
    height: Math.abs(band.baseY - band.valueEdgeY)
    clip: true

    Rectangle {
      anchors.horizontalCenter: parent.horizontalCenter
      width: parent.width
      height: fill.height + fill.corner
      // A boost grows up, so its rounded centre cap is drawn below the clip;
      // a cut grows down and its cap sits above it. The far end of the rounded
      // rectangle falls outside the clip in both directions, leaving the value
      // edge straight and the centre edge round.
      y: band.shownGain >= 0 ? -fill.corner : 0
      radius: fill.corner
      color: band.selected ? Ui.tint("accent", 0.95) : Ui.solid("accent")
    }
  }

  Rectangle {
    id: cap

    anchors.horizontalCenter: parent.horizontalCenter
    y: band.valueEdgeY - height / 2
    width: band.capWidth
    height: 2
    // The selected band's peak stays white: it is the terminator the drag
    // paints, kept after release so the band the header is editing is still
    // readable from the ladder. Hover alone keeps the accent color.
    color: band.selected || band.dragging
      ? Ui.solid("foreground_0") : Ui.solid("accent")
  }

  MouseArea {
    id: lane

    anchors.fill: parent
    hoverEnabled: true
    // A powered-off ladder is inert; keep the pointer honest about it rather
    // than offering the same hand cursor the live bars use.
    cursorShape: band.enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton

    // A left press selects the band and arms the gesture. A click on a band
    // that was not already selected stops there: the first click is the
    // choice, the next is the value. Past the 6px threshold the pointer writes
    // continuously, so a select-and-drag in one motion still works; the tween
    // stays on for both, so even a dense stream of drag updates is drawn as a
    // slide rather than one step per position event.
    onPressed: function(mouse) {
      // Right-click is the dismissal of the bar that is already chosen, not a
      // second way to choose. A right-click on a different bar is ignored, so
      // clearing a picked band stays a gesture on that band itself.
      if (mouse.button === Qt.RightButton) {
        if (band.selected) band._deselect()
        return
      }
      if (mouse.button !== Qt.LeftButton) return
      // Read before `activated`: the selected signal itself sets the
      // parent's selected index and would make every press look like a
      // repeat click on an already chosen band.
      band.pressSelected = band.selected
      band.forceActiveFocus()
      band.activated()
      band.dragging = false
      band.pressY = mouse.y
    }
    onPositionChanged: function(mouse) {
      if (!pressed || !(mouse.buttons & Qt.LeftButton)) return
      if (Math.abs(mouse.y - band.pressY) <= 6) return
      band.dragging = true
      band.moved(band._gainAt(mouse.y))
    }
    onReleased: function(mouse) {
      if (mouse.button !== Qt.LeftButton) return
      // A plain click on a band that was not selected yet has already done its
      // job in `onPressed`: it chose the band. Writing the y here would move a
      // bar the user only meant to pick, so that first click writes nothing.
      // The next click, or a press that crossed the drag threshold, writes the
      // value. The peak keeps its color either way: selection outlives the
      // gesture.
      const wasSelected = band.pressSelected
      const dragged = band.dragging
      band.pressSelected = false
      band.dragging = false
      if (!wasSelected && !dragged) return
      band.moved(band._gainAt(mouse.y))
    }
    onCanceled: {
      band.pressSelected = false
      band.dragging = false
    }
    // Middle click is the per-band reset: gain, centre and Q all go back to
    // the ladder's defaults. Left remains the value gesture.
    onClicked: function(mouse) {
      if (mouse.button === Qt.MiddleButton) band.resetRequested()
    }
    // No double-click detent: a second click at the same point must stay at
    // that point, not flash through 0 dB. The centre is still clickable like
    // every other value, and Home remains the keyboard detent.
  }

  WheelHandler {
    acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad

    onWheel: function(event) {
      const delta = event.angleDelta.y > 0 ? band.step
        : (event.angleDelta.y < 0 ? -band.step : 0)
      if (delta === 0) return
      band.activated()
      band._stepBy(delta)
    }
  }

  Keys.onPressed: function(event) {
    if (!band.enabled) return
    if (event.key === Qt.Key_Escape) {
      event.accepted = true
      band._deselect()
      return
    }
    const s = band.step
    const page = s * 6
    if (event.key === Qt.Key_Up) {
      event.accepted = true
      band._stepBy(s)
      return
    }
    if (event.key === Qt.Key_Down) {
      event.accepted = true
      band._stepBy(-s)
      return
    }
    if (event.key === Qt.Key_Right) {
      event.accepted = true
      band.nextRequested()
      return
    }
    if (event.key === Qt.Key_Left) {
      event.accepted = true
      band.previousRequested()
      return
    }
    if (event.key === Qt.Key_PageUp) {
      event.accepted = true
      band._stepBy(page)
      return
    }
    if (event.key === Qt.Key_PageDown) {
      event.accepted = true
      band._stepBy(-page)
      return
    }
    // Home is the centre detent rather than the bottom of the scale. On an
    // equalizer the position a keyboard needs to find is 0 dB - the value at
    // the middle of the lane - and the extremes are two ends a sustained key
    // reaches at the step.
    if (event.key === Qt.Key_Home) {
      event.accepted = true
      band.moved(0)
      return
    }
    if (event.key === Qt.Key_End) {
      event.accepted = true
      band.moved(band.maximum)
    }
  }

  onActiveFocusChanged: {
    if (band.enabled && band.activeFocus) band.activated()
  }

  Accessible.role: Accessible.Slider
  Accessible.name: band.frequencyLabel === ""
    ? "Equalizer band" : "Equalizer band " + band.frequencyLabel
  Accessible.description: (band.gain > 0 ? "+" : "") + band.gain.toFixed(1) + " dB"
  Accessible.onIncreaseAction: if (band.enabled) {
    band.activated()
    band._stepBy(band.step)
  }
  Accessible.onDecreaseAction: if (band.enabled) {
    band.activated()
    band._stepBy(-band.step)
  }
}
