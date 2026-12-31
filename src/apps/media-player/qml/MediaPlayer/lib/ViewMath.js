// Pure fit, raster and anchor arithmetic for the media player's image stage.
// The holder owns the view state (scale, pan, rotation, fit mode); these
// helpers compute the geometry from live arguments without mutating them, so
// the stage and the holder use the same rules and the math stays unit-drivable.
.pragma library

.import "../MediaPlayerMeta.js" as Meta

// The axis-aligned bounding box of a rectangle turned by `degrees`. A
// quarter-turn swaps width and height; intermediate angles are widest at 45
// degrees, which is the bound used while a turn is still animating.
function rotatedFootprint(w, h, degrees) {
  const a = degrees * Math.PI / 180
  const c = Math.abs(Math.cos(a))
  const s = Math.abs(Math.sin(a))
  return { ew: w * c + h * s, eh: w * s + h * c }
}

// The scale that fits a rotated extent inside `fitW` x `fitH`. Invalid or
// unmeasured input returns 1.0 so a single frame never collapses the stage.
function fitScale(iw, ih, fitW, fitH, viewportW, degrees) {
  if (iw <= 0 || ih <= 0 || viewportW <= 0 || fitH <= 0) return 1.0
  const box = rotatedFootprint(iw, ih, degrees)
  if (!(box.ew > 0) || !(box.eh > 0)) return 1.0
  return Math.min(fitW / box.ew, fitH / box.eh)
}

// Vector fit uses the intrinsic probe extent, not the raster extent, and
// measures the widest footprint across the whole turn rather than only the
// target quarter-turn axes.
function vectorFit(vw, vh, fitW, fitH, viewportW, degrees) {
  return fitScale(vw, vh, fitW, fitH, viewportW, degrees)
}

// Device-pixel vector raster size, bucketed on the long side so the aspect
// ratio stays exact. Returns {width: 0, height: 0} until the probe lands.
function vectorRaster(vw, vh, scale, dpr, bucketLong) {
  if (!(vw > 0) || !(vh > 0)) return { width: 0, height: 0 }
  const dw = vw * scale * dpr
  const dh = vh * scale * dpr
  const need = Math.max(dw, dh)
  if (!(need > 0)) return { width: 0, height: 0 }
  const k = bucketLong(need) / need
  return {
    width: Math.max(1, Math.round(dw * k)),
    height: Math.max(1, Math.round(dh * k))
  }
}

// The projection of a viewport point into the image's unrotated, unscaled
// coordinates relative to its centre. Used to anchor a zoom step under the
// pointer from the live transform.
function anchorLocal(px, py, viewportW, fitCenterY, panLiveX, panLiveY, degrees, scale) {
  const dx = px - viewportW / 2 - panLiveX
  const dy = py - fitCenterY - panLiveY
  const a = degrees * Math.PI / 180
  const c = Math.cos(a)
  const s = Math.sin(a)
  return {
    x: (dx * c + dy * s) / scale,
    y: (-dx * s + dy * c) / scale
  }
}

// The anchor-locked pan at a given animated scale, derived from the same
// frame so the point under the pointer stays fixed through a zoom tween.
function anchorPan(localX, localY, anchorX, anchorY, fitCenterY, viewportW, degrees, scale) {
  const a = degrees * Math.PI / 180
  const c = Math.cos(a)
  const s = Math.sin(a)
  return {
    x: anchorX - viewportW / 2 - scale * (localX * c - localY * s),
    y: anchorY - fitCenterY - scale * (localX * s + localY * c)
  }
}

// The next zoom scale from the displayed one. Very large photos fit below
// the nominal floor, so the floor follows the live fit to keep "zoom out"
// from zooming in.
function zoomTarget(from, direction, step, maximum, minimum, fit) {
  const floor = Math.min(minimum, fit)
  const target = direction > 0
    ? Math.min(from * step, maximum)
    : Math.max(from / step, floor)
  return !(target > 0) || Math.abs(target - from) < 0.000001 ? from : target
}

// The nearest upright equivalent of the current visual angle: resetting from
// 270 goes to 360 (+90), not 0 (-270), so the tween never takes the long way.
function uprightAngle(angle, normalized) {
  if (normalized === 0) return angle
  const down = angle - normalized
  const up = down + 360
  return (angle - down <= up - angle) ? down : up
}

// The vector raster bucket, re-exported here so callers need only one library.
function bucketLong(n) {
  return Meta.bucketLong(n)
}
