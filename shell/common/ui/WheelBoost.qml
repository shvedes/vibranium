pragma ComponentBehavior: Bound

import QtQuick

// Faster mouse-wheel scrolling for one Flickable/ListView/GridView.
// Qt's native wheel pace (about a hundred pixels a notch) reads slow on
// the surfaces that use this handler, so the wheel is taken over here:
// an accepted event scrolls `target` by the wheel delta scaled by
// `factor`, clamped to its range. Trackpad pixel deltas keep their own
// magnitude and are scaled the same way. Declare it as a child of the
// item that bounds the scroll area (usually the list's container) and
// point `scrollTarget` at the Flickable; no scroll target means no-op.
WheelHandler {
  id: root

  // The Flickable to scroll: a Flickable, ListView or GridView.
  property Flickable scrollTarget: null
  // Speed multiplier over the native pace. 1.5 is a slight increase on
  // a notch wheel and stays smooth on a trackpad.
  property real factor: 1.5

  acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
  onWheel: event => {
    const f = root.scrollTarget
    if (!f) return
    const pixel = event.pixelDelta.y
    const angle = event.angleDelta.y
    const d = (pixel !== 0 ? pixel : angle * 0.8) * root.factor
    if (!isFinite(d) || d === 0) return
    const minY = f.originY ?? 0
    const maxY = minY + Math.max(0, f.contentHeight - f.height)
    f.contentY = Math.max(minY, Math.min(maxY, f.contentY - d))
    event.accepted = true
  }
}
