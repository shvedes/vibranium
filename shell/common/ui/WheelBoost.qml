pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// The shell-wide wheel handler for Flickable/ListView/GridView panes:
// the File Manager's wheel model, shared. A discrete detent is
// normalized from its angle delta and tweened by a short OutCubic
// glide to the accumulated destination, while smooth pixel streams
// (trackpad strokes, high-resolution wheels) apply directly with no
// animation. Detents are recognized by shape, not device: a full
// notch is |angleDelta| >= 120 on either axis (its pixelDelta beside
// it is a token angle/8 on Wayland and must not shadow the angle).
// Consumers adapt the travel per pane through the step bindings
// (row pitch for lists, cell fraction for grids); the compact-list
// column walk is `verticalToHorizontal`. Declare it as a child of
// the item that bounds the scroll area (usually the list's container,
// below any MouseArea that must see Ctrl-wheel first) and point
// `scrollTarget` at the Flickable; no scroll target means no-op.
WheelHandler {
  id: root

  // The Flickable to scroll: a Flickable, ListView or GridView.
  property Flickable scrollTarget: null
  // Optional per-event override: a function(x, y, delta) returning the
  // Flickable to scroll for a wheel at that position in the parent's
  // coordinates (stacked scroll regions sharing one handler; delta is
  // the vertical wheel travel in px, positive when wheeling up). Null
  // keeps scrollTarget.
  property var targetAt: null
  // Pixels per detent notch, per axis (`stepX` <= 0 reuses `step`):
  // consumers bind their row/cell pitch (e.g. 3 * rowHeight lists,
  // 0.6 * cellHeight grids).
  property real step: 144
  property real stepX: -1
  // Compact-list walk: no vertical overflow, so vertical wheel travel
  // drives contentX instead (horizontal travel still drives X).
  property bool verticalToHorizontal: false
  // Per-surface wheel-speed override: multiplies wheel travel at
  // intake (detent-normalized and pixel streams alike) before any
  // axis remap. 1 = library behavior; programmatic glides
  // (glideTo/boostBy/scrollXBy) are NOT scaled. Non-positive
  // values fall back to 1.
  property real speed: 1
  // Wheel chords owned by another handler below (e.g. Ctrl+wheel
  // zoom): events carrying all of these modifiers are left
  // unaccepted for the next handler in the chain.
  property int ignoreModifiers: Qt.NoModifier

  // The detent tween's pace: long enough that per-tick retargeting
  // from the current position reads as one continuous glide
  // instead of a stutter of short restarts.
  readonly property int _wheelMs: Math.max(220, Math.round(Ui.normalMs * 1.45))

  acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
  onWheel: event => {
    if (root.ignoreModifiers !== Qt.NoModifier
        && (event.modifiers & root.ignoreModifiers) === root.ignoreModifiers)
      return
    const pixel = event.pixelDelta
    const angle = event.angleDelta
    const fullNotch = Math.abs(angle.y) >= 120 || Math.abs(angle.x) >= 120
    const stepX = root.stepX > 0 ? root.stepX : root.step
    let dy = (angle.y !== 0 && (pixel.y === 0 || fullNotch))
      ? (angle.y / 120) * root.step : pixel.y
    let dx = (angle.x !== 0 && (pixel.x === 0 || fullNotch))
      ? (angle.x / 120) * stepX : pixel.x
    const spd = root.speed > 0 ? root.speed : 1
    if (spd !== 1) {
      dy *= spd
      dx *= spd
    }
    if (root.verticalToHorizontal) {
      dx = dx !== 0 ? dx : dy
      dy = 0
    }
    if (dy === 0 && dx === 0) return
    if (!isFinite(dy) || !isFinite(dx)) return
    const direct = ((pixel.y !== 0 || pixel.x !== 0) && !fullNotch)
      || !MotionPolicy.enabled
    if (root.scrollBy(event.x, event.y, dy, dx, direct)) event.accepted = true
  }

  // Scroll the resolved target by (dx, dy) px (positive = left/up) at
  // (x, y) in the parent's coordinates. Direct application lands in
  // the same frame; the tween path accumulates onto the running
  // destination per axis and retargets from the current position.
  // Returns true when the delta was taken.
  function scrollBy(x, y, dy, dx, direct) {
    if (!isFinite(dy) || !isFinite(dx) || (dy === 0 && dx === 0)) return false
    const f = root.targetAt ? root.targetAt(x, y, dy) : root.scrollTarget
    if (!f) return false
    const minY = f.originY ?? 0
    const maxY = minY + Math.max(0, f.contentHeight - f.height)
    const minX = f.originX ?? 0
    const maxX = minX + Math.max(0, f.contentWidth - f.width)
    if (direct) {
      scrollAnimY.stop()
      scrollAnimX.stop()
      f.contentY = Math.max(minY, Math.min(maxY, f.contentY - dy))
      f.contentX = Math.max(minX, Math.min(maxX, f.contentX - dx))
      return true
    }
    const targetY = Math.max(minY, Math.min(maxY,
      ((scrollAnimY.running && scrollAnimY.target === f)
        ? scrollAnimY.to : f.contentY) - dy))
    const targetX = Math.max(minX, Math.min(maxX,
      ((scrollAnimX.running && scrollAnimX.target === f)
        ? scrollAnimX.to : f.contentX) - dx))
    scrollAnimY.stop()
    scrollAnimX.stop()
    if (Math.abs(targetY - f.contentY) > 0.5) {
      scrollAnimY.duration = root._wheelMs
      scrollAnimY.target = f
      scrollAnimY.from = f.contentY
      scrollAnimY.to = targetY
      scrollAnimY.restart()
    }
    if (Math.abs(targetX - f.contentX) > 0.5) {
      scrollAnimX.duration = root._wheelMs
      scrollAnimX.target = f
      scrollAnimX.from = f.contentX
      scrollAnimX.to = targetX
      scrollAnimX.restart()
    }
    return true
  }

  // Backwards-compatible name for the tween path (positive = up).
  function boostBy(x, y, d) {
    return root.scrollBy(x, y, d, 0, !MotionPolicy.enabled)
  }

  // Horizontal-only tween by `delta` px (positive = left), resolving
  // through this instance's own scrollTarget — the File Manager
  // horizontal-scrollbar strip's delegate; shares the pane tweens so
  // wheel-over-strip can never snap against wheel-over-pane.
  function scrollXBy(delta) {
    return root.scrollBy(0, 0, 0, delta, !MotionPolicy.enabled)
  }

  // Stop tweens aimed at `view` (the owner's clamp/reset path);
  // tweens belonging to other targets are left alone.
  function cancelScroll(view) {
    if (scrollAnimY.target === view) scrollAnimY.stop()
    if (scrollAnimX.target === view) scrollAnimX.stop()
  }

  // Programmatic glide of `f` to `y` on the same tween the wheel
  // pursues, so a consumer glide and a wheel boost can never fight
  // over `contentY` (one writer per scroll target): a wheel event
  // mid-glide accumulates onto the glide destination, exactly as
  // mid-boost. `durationMs` is the glide's own pace; wheel ticks
  // afterwards restore `_wheelMs`.
  function glideTo(f, y, durationMs) {
    if (!f) return
    const minY = f.originY ?? 0
    const maxY = minY + Math.max(0, f.contentHeight - f.height)
    const toY = Math.max(minY, Math.min(maxY, y))
    scrollAnimY.stop()
    const ms = Number(durationMs) || 0
    if (!MotionPolicy.enabled || ms <= 0
        || Math.abs(toY - f.contentY) <= 0.5) {
      f.contentY = toY
      return
    }
    scrollAnimY.duration = ms
    scrollAnimY.target = f
    scrollAnimY.from = f.contentY
    scrollAnimY.to = toY
    scrollAnimY.restart()
  }

  // Declared properties, not bare children: WheelHandler's default
  // property does not accept animation children.
  property NumberAnimation scrollAnimY: NumberAnimation {
    property: "contentY"
    duration: root._wheelMs
    easing.type: Easing.OutCubic
  }

  property NumberAnimation scrollAnimX: NumberAnimation {
    property: "contentX"
    duration: root._wheelMs
    easing.type: Easing.OutCubic
  }
}
