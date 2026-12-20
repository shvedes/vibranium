pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import "../Vibranium/Common/Core/text/Format.js" as Format
import "../Vibranium/Common/Core/math/Range.js" as Range

// The mixer's volume slider: a thin wrapper over the shared `SliderRow` in
// its track-only, 6px-lane form. The gesture, fill, unity mark and keyboard
// all live in `SliderRow` now; this file owns only the volume lane's API —
// `value`/`maximum` instead of `from`/`to`, the shell's volume `step`, and
// the lane's fixed 200x6 footprint, which every mixer row measures itself
// against.
//
// The lane's pointer rule is `SliderRow`'s no-jump form, the rule this
// slider always had: a press writes nothing, a drag past the 6px threshold
// writes per move, and the release always writes at the pointer, so a click
// commits on release rather than on press. The unity mark sits at
// `1 / maximum` while the cap runs past unity, and a muted row empties the
// fill while leaving `value` (and every readout the row owns) untouched.
//
// The value is only ever WRITTEN through `moved` - never assigned here -
// so the owner keeps its binding and this component stays stateless, which
// is what makes the same instance reusable for a device row, a stream row
// and a per-channel row.
Item {
  id: slider

  required property real value
  required property real maximum
  property bool muted: false
  // One step per keypress and per wheel notch, from the shell's own volume
  // step - the same number the bar's island steps by, so a keyboard move here
  // and a wheel move there land on the same level. A caller with a different
  // step sets it here.
  property real step: CoreAudio.step
  property bool interactive: true

  signal moved(real v)

  // The value as a fraction of this slider's own cap, kept for callers that
  // read it: a muted row reads zero, and a caller with a zero cap does not
  // divide by it.
  readonly property real ratio: slider.muted || !(slider.maximum > 0) ? 0
    : Range.clamp01(slider.value / slider.maximum)

  // The one fader length for the whole mixer, hardcoded: every slider in the
  // app is this wide, whatever the window is doing. A fader that grew with the
  // row is what stopped the meters lining up - "as wide as the fader above it"
  // inherits whatever the fader decided to be - and a level column that
  // stretches from 200px to 1000px across two window sizes makes the whole list
  // unreadable. The name column takes the slack instead, so a wider window buys
  // longer device names rather than longer bars.
  implicitWidth: 200
  implicitHeight: 6
  height: 6

  // There is no thumb, and that is a decision rather than an omission: a 6px
  // track with a 12px knob on it is read as a handle that has to be grabbed,
  // and in a mixer that handle is a lie - the whole bar is the target, the fill
  // already ends exactly where the value is, and a drag starts anywhere on the
  // track rather than on the knob. The fill's leading edge, the percentage
  // readout beside the track in the owning row, and the drag itself carry
  // the affordance; the keyboard is carried by the inner row's own keys and
  // Accessible actions.
  //
  // Reachable with Tab through the inner row (`activeFocusOnTab` follows
  // `interactive` there), never focused on construction: a window full of
  // rows that all grab focus at once has no focus at all.
  SliderRow {
    anchors.fill: parent

    trackOnly: true
    value: slider.value
    from: 0
    to: slider.maximum
    step: slider.step
    jumpOnPress: false
    // The old lane's 6px track inside a 22px pointer target (-8px margins).
    hitHeight: 22
    muted: slider.muted
    // The unity mark, gated on the lane itself as it always was: a 1.0
    // maximum has nothing beyond 100% to mark.
    unityAt: slider.maximum > 1 ? 1 / slider.maximum : -1
    interactive: slider.interactive

    Accessible.name: "Volume"
    // The value rides the accessible description rather than Accessible.value:
    // this Qt's Accessible attached object has no value/minimum/maximum members
    // (they are proposed, not implemented), so a bound one would be a property
    // that does not exist rather than a value a screen reader could read.
    Accessible.description: Format.percent(slider.value)

    onMoved: function(v) { slider.moved(v) }
  }
}
