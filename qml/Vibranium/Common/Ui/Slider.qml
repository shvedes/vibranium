pragma ComponentBehavior: Bound

// Aliased because this component exports the name Slider from qs.common: an
// unaliased import would make the bare name resolve back to this wrap, and
// the native range behavior would be replaced by the wrapper with no error.
import QtQuick.Controls as Ctl
import Vibranium.Common.Ui 1.0

// The native range control with the shell's chrome removed.
//
// SliderRow is the other half of this vocabulary: the track-only row the
// settings and mixer lanes use, with the readout and the pointer rules built
// in. This is the control underneath a surface that draws its own lane - the
// archive dialog's tick scale and block handle, the video preview's seek lane
// - so it keeps the native press, drag, wheel, key and accessibility behavior
// and leaves `background` and `handle` to the consumer. Zero padding makes
// `availableWidth` the exact lane a consumer's geometry is measured against,
// and the stock chrome is dropped so a consumer that wants none writes none.
Ctl.Slider {
  leftPadding: 0
  rightPadding: 0
  topPadding: 0
  bottomPadding: 0
  background: null
  handle: null
}
