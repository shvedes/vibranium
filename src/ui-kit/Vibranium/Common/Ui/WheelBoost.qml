pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// The shell-wide wheel handler for Flickable/ListView/GridView panes:
// the File Manager's wheel model, shared. A discrete detent is
// normalized from its angle delta and tweened by a short OutCubic
// glide to the accumulated destination, while smooth streams
// (trackpad strokes, high-resolution wheels) apply directly with no
// animation. Detents are recognized by shape, not device: a full
// notch is |angleDelta| >= 120 on either axis.
//
// The angle delta is the travel authority on either axis whenever it
// is present; pixelDelta is only the fallback for an axis carrying no
// angle delta. On Wayland pixelDelta is not screen pixels: a wheel
// notch arrives beside ~10-15 surface units of axis travel, and a
// touchpad stroke's axis travel is in those same surface units, with
// Qt synthesizing the angle delta from them (angle = 12 * axis).
// Taking pixelDelta literally therefore moves a whole touchpad
// stroke by a few dozen content pixels where one mouse notch moves
// `step`. Normalizing the angle delta by 120 and scaling by the
// pane's `step` puts ten surface units of stroke at one notch of
// travel, the rule Kirigami's WheelHandler and the text editor use.
// A touchpad stroke that ends moving keeps gliding: the content
// velocity sampled over the stroke's last window carries into a
// constant-deceleration glide on the ScrollEnd edge, grabbed flat
// by the next stroke and absorbed by the next detent, which
// retargets the same tween. Consumers adapt the travel per pane
// through the step bindings (row pitch for lists, cell fraction for
// grids); the compact-list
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

  // Kinetic touchpad glide: a stroke's content velocity sampled
  // over the last `_padWindowMs` carries into a constant-
  // deceleration glide on its ScrollEnd edge (the OutQuad profile
  // is exactly that glide: stop distance v^2 / 2a, stop time
  // 2D / v). Detents never enter the sampler, platform momentum
  // phases apply directly without re-arming it, and there is no
  // glide while motion is disabled.
  readonly property int _padWindowMs: 100
  readonly property int _padMinVelocity: 120
  readonly property real _padMaxVelocity: 2500
  readonly property real _padDecel: 2400
  // Qt::ScrollPhase values, exposed to QML as numbers.
  readonly property int _phaseBegin: 1
  readonly property int _phaseUpdate: 2
  readonly property int _phaseEnd: 3
  property var _padSamples: []
  property var _padTarget: null

  acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
  onWheel: event => root.handleWheel(event)

  // One wheel event in content pixels (positive = left/up): the angle
  // delta normalized by 120 and scaled by the per-axis step when the
  // axis carries one, else the literal pixel delta. `direct` is true
  // for every non-detent stream (trackpad strokes, high-resolution
  // wheels, pixel-only axes) and whenever motion is disabled; detents
  // tween. `speed` scales the intake before the axis remap.
  function wheelDelta(event) {
    const pixel = event.pixelDelta
    const angle = event.angleDelta
    const fullNotch = Math.abs(angle.y) >= 120 || Math.abs(angle.x) >= 120
    const stepX = root.stepX > 0 ? root.stepX : root.step
    let dy = angle.y !== 0 ? (angle.y / 120) * root.step : pixel.y
    let dx = angle.x !== 0 ? (angle.x / 120) * stepX : pixel.x
    const spd = root.speed > 0 ? root.speed : 1
    if (spd !== 1) {
      dy *= spd
      dx *= spd
    }
    if (root.verticalToHorizontal) {
      dx = dx !== 0 ? dx : dy
      dy = 0
    }
    return { dy: dy, dx: dx, direct: !fullNotch || !MotionPolicy.enabled }
  }

  // The delivered wheel event, end to end: chords owned elsewhere
  // pass through, a stroke's end edge launches the kinetic glide
  // from its sampled velocity, and every other frame converts and
  // applies. Finger-stroke frames (ScrollUpdate, direct travel)
  // feed the velocity sampler with the content position they land
  // on; a new stroke's first frame grabs any glide in flight by
  // applying directly, as `scrollBy` already stops the tweens.
  function handleWheel(event) {
    if (root.ignoreModifiers !== Qt.NoModifier
        && (event.modifiers & root.ignoreModifiers) === root.ignoreModifiers)
      return
    const phase = event.phase ?? 0
    if (phase === root._phaseBegin) {
      root._stopPad()
      return
    }
    if (phase === root._phaseEnd) {
      if (root._padTarget !== null && MotionPolicy.enabled
          && root._launchPad(root._padTarget))
        event.accepted = true
      root._clearPad()
      return
    }
    const travel = root.wheelDelta(event)
    if ((travel.dy === 0 && travel.dx === 0)
        || !isFinite(travel.dy) || !isFinite(travel.dx)) return
    const stroke = phase === root._phaseUpdate && travel.direct
      && MotionPolicy.enabled
    const f = stroke
      ? (root.targetAt ? root.targetAt(event.x, event.y, travel.dy)
        : root.scrollTarget)
      : null
    if (!root.scrollBy(event.x, event.y, travel.dy, travel.dx, travel.direct))
      return
    event.accepted = true
    if (f === null || f === undefined) return
    if (root._padTarget !== f) {
      root._padSamples = []
      root._padTarget = f
    }
    const now = Date.now()
    root._padSamples.push({ t: now, x: f.contentX, y: f.contentY })
    while (root._padSamples.length > 0
        && now - root._padSamples[0].t > root._padWindowMs)
      root._padSamples.shift()
  }

  function _clearPad() {
    root._padSamples = []
    root._padTarget = null
  }

  // A new stroke grabs the content: stop any glide aimed at the
  // sampled target where it is; the frames that follow land from
  // the stopped position.
  function _stopPad() {
    if (root._padTarget !== null) root.cancelScroll(root._padTarget)
    root._clearPad()
  }

  // Content velocity (px/s, positive toward the content's end) over
  // the sampled window ending at the last stroke frame. The window
  // is pruned against now, and a last frame gone stale (the finger
  // was held still before lifting) carries no glide.
  function _padVelocity() {
    const zero = { vx: 0, vy: 0 }
    const samples = root._padSamples
    if (samples.length < 2) return zero
    const now = Date.now()
    const last = samples[samples.length - 1]
    if (now - last.t > 40) return zero
    let first = last
    for (let i = samples.length - 1; i >= 0; i--) {
      if (now - samples[i].t > root._padWindowMs) break
      first = samples[i]
    }
    const spanMs = last.t - first.t
    if (spanMs < 40) return zero
    const spanS = spanMs / 1000
    return { vx: (last.x - first.x) / spanS, vy: (last.y - first.y) / spanS }
  }

  // Launch the glide on both axes from the sampled velocity,
  // clamped to the content bounds. An axis whose detent tween is
  // already running keeps it; the glide to the tween destination
  // is that axis's momentum. Returns true when a glide started.
  function _launchPad(f) {
    const v = root._padVelocity()
    const minY = f.originY ?? 0
    const maxY = minY + Math.max(0, f.contentHeight - f.height)
    const minX = f.originX ?? 0
    const maxX = minX + Math.max(0, f.contentWidth - f.width)
    const glideY = scrollAnimY.running && scrollAnimY.target === f
      ? false
      : root._glideAxis(scrollAnimY, f, f.contentY, v.vy, minY, maxY)
    const glideX = scrollAnimX.running && scrollAnimX.target === f
      ? false
      : root._glideAxis(scrollAnimX, f, f.contentX, v.vx, minX, maxX)
    return glideY || glideX
  }

  // One axis of the glide under constant deceleration: stop
  // distance from the release velocity, duration from the clamped
  // distance at that same initial velocity (OutQuad).
  function _glideAxis(anim, f, pos, velocity, minPos, maxPos) {
    const v = Math.max(-root._padMaxVelocity,
      Math.min(root._padMaxVelocity, velocity))
    if (!isFinite(v) || Math.abs(v) < root._padMinVelocity) return false
    const stop = (v * v) / (2 * root._padDecel)
    const to = Math.max(minPos, Math.min(maxPos, pos + (v < 0 ? -stop : stop)))
    const dist = Math.abs(to - pos)
    if (dist <= 2) return false
    anim.stop()
    anim.duration = Math.max(1, Math.round((2 * dist / Math.abs(v)) * 1000))
    anim.easing.type = Easing.OutQuad
    anim.target = f
    anim.from = pos
    anim.to = to
    anim.restart()
    return true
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
      scrollAnimY.easing.type = Easing.OutCubic
      scrollAnimY.target = f
      scrollAnimY.from = f.contentY
      scrollAnimY.to = targetY
      scrollAnimY.restart()
    }
    if (Math.abs(targetX - f.contentX) > 0.5) {
      scrollAnimX.duration = root._wheelMs
      scrollAnimX.easing.type = Easing.OutCubic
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
  // tweens belonging to other targets are left alone. A kinetic
  // stroke sampled on `view` dies with it.
  function cancelScroll(view) {
    if (scrollAnimY.target === view) scrollAnimY.stop()
    if (scrollAnimX.target === view) scrollAnimX.stop()
    if (root._padTarget === view) root._clearPad()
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
    scrollAnimY.easing.type = Easing.OutCubic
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
