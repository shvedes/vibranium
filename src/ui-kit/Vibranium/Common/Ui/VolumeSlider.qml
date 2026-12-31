pragma ComponentBehavior: Bound

import QtQuick
import "../Core/text/Format.js" as Format
import Vibranium.Common.Ui 1.0

// The volume lane shared by the mixer rows and the bar's volume island: the
// shared `SliderRow` in its track-only, 6px form. The gesture, fill, unity
// mark and keyboard all live in `SliderRow`; this file owns only the volume
// lane's API — `value`/`maximum` instead of `from`/`to`, the 1% pointer grid,
// the volume wheel step, and the lane's 200x6 footprint, which the mixer rows
// measure themselves against.
//
// The lane's pointer rule is `SliderRow`'s no-jump form: a press writes
// nothing, a drag past the 6px threshold writes per move, and the release
// always writes at the pointer, so a click commits on release rather than on
// press. Pointer clicks, drags and arrow keys stay on the 1% grid so a click
// lands where the pointer is, while the wheel keeps the caller's coarser
// volume step. The focus ring stays off: a volume lane reads as a scrub lane,
// and the ring looked like a bug when clicked or dragged. The unity mark sits
// at `1 / maximum` while the cap runs past unity, and a muted row empties the
// fill while leaving `value` (and every readout the caller owns) untouched.
//
// The value is only ever WRITTEN through `moved` - never assigned here - so
// the owner keeps its binding and this component stays stateless, which is
// what makes the same instance reusable for a device row, a stream row, a
// per-channel row and the bar's volume island. A caller sizes the pointer
// target with `hitHeight` (the mixer rows use the default 22px lane; the bar
// island's lanes are 18px).
SliderRow {
  id: slider

  required property real maximum

  from: 0
  to: slider.maximum
  step: 0.01
  // The caller's volume step drives the wheel; 5% matches the default shell
  // step when a caller passes nothing.
  wheelStep: 0.05
  trackOnly: true
  jumpOnPress: false
  showFocusRing: false
  // The mixer's row lane: a 6px track inside a 22px pointer target.
  hitHeight: 22
  unityAt: slider.maximum > 1 ? 1 / slider.maximum : -1
  implicitWidth: 200
  implicitHeight: 6
  height: 6

  Accessible.name: "Volume"
  Accessible.description: Format.percent(slider.value)
}
