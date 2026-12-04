// Pure region geometry: the region overlay's normalize/clamp primitive, the
// window-to-frame mapping, the shared resize-handle table and the drag that
// resizes a finished selection. Everything else this module used to carry
// belonged to the retired fullscreen annotation editor; the media player draws
// from common/image/AnnotationPaint.js and keeps its own document.
//
// Every function takes its state as arguments; nothing reads a live view, so
// the library stays unit-drivable.
.pragma library
.import "../../common/capture/RectMath.js" as RectMath

function _finite(value) {
  return RectMath.finite(value)
}

// Corner pair -> non-negative rect.
function normRect(x1, y1, x2, y2) {
  return RectMath.normRect(x1, y1, x2, y2)
}

// Map a rect from overlay/window logical pixels into the saved frame's pixel
// grid. A zero or non-finite ratio reads as 1:1, so a first frame after a
// resize does not throw the selection to the origin.
function mapRectToFrame(rect, frameW, frameH, viewW, viewH) {
  if (rect === null || rect === undefined) return RectMath.zeroRect()
  const x = _finite(rect.x) ? rect.x : 0
  const y = _finite(rect.y) ? rect.y : 0
  const w = _finite(rect.w) ? rect.w : 0
  const h = _finite(rect.h) ? rect.h : 0
  const fw = _finite(frameW) && frameW > 0 ? frameW : 0
  const fh = _finite(frameH) && frameH > 0 ? frameH : 0
  const vw = _finite(viewW) && viewW > 0 ? viewW : 0
  const vh = _finite(viewH) && viewH > 0 ? viewH : 0
  const rawSx = fw > 0 && vw > 0 ? fw / vw : 1
  const rawSy = fh > 0 && vh > 0 ? fh / vh : 1
  const sx = _finite(rawSx) ? rawSx : 1
  const sy = _finite(rawSy) ? rawSy : 1
  const rx = x * sx
  const ry = y * sy
  const rw = w * sx
  const rh = h * sy
  return {
    x: _finite(rx) ? rx : 0,
    y: _finite(ry) ? ry : 0,
    w: _finite(rw) ? rw : 0,
    h: _finite(rh) ? rh : 0
  }
}

// The eight resize spots of a selection box - corners and edge midpoints -
// as fractions of the box with the cursor each one advertises. One table,
// because the region overlay and the viewer's crop frame index the same eight
// in the same order; a row inserted in one copy would silently shift the
// cursor on the other surface.
//
// Corners sit on even indexes, edge midpoints on odd ones.
function resizeSpots() {
  return [
    { fx: 0, fy: 0, cur: Qt.SizeFDiagCursor },
    { fx: 0.5, fy: 0, cur: Qt.SizeVerCursor },
    { fx: 1, fy: 0, cur: Qt.SizeBDiagCursor },
    { fx: 1, fy: 0.5, cur: Qt.SizeHorCursor },
    { fx: 1, fy: 1, cur: Qt.SizeFDiagCursor },
    { fx: 0.5, fy: 1, cur: Qt.SizeVerCursor },
    { fx: 0, fy: 1, cur: Qt.SizeBDiagCursor },
    { fx: 0, fy: 0.5, cur: Qt.SizeHorCursor }
  ]
}

// A finished rect resized by dragging one handle: the dragged side follows the
// pointer, the opposite side stays fixed, and dragging past it flips the rect
// through min/max. spot is a resizeSpots entry, so fx and fy are 0, 0.5 or 1.
function resizeFromHandle(orig, spot, mx, my) {
  const fx0 = orig.x
  const fy0 = orig.y
  const fx1 = orig.x + orig.w
  const fy1 = orig.y + orig.h
  let rx0 = fx0
  let rx1 = fx1
  let ry0 = fy0
  let ry1 = fy1
  if (spot.fx === 0) {
    if (mx <= fx1) {
      rx0 = mx
      rx1 = fx1
    } else {
      rx0 = fx1
      rx1 = mx
    }
  } else if (spot.fx === 1) {
    if (mx >= fx0) {
      rx0 = fx0
      rx1 = mx
    } else {
      rx0 = mx
      rx1 = fx0
    }
  }
  if (spot.fy === 0) {
    if (my <= fy1) {
      ry0 = my
      ry1 = fy1
    } else {
      ry0 = fy1
      ry1 = my
    }
  } else if (spot.fy === 1) {
    if (my >= fy0) {
      ry0 = fy0
      ry1 = my
    } else {
      ry0 = my
      ry1 = fy0
    }
  }
  return { x: rx0, y: ry0, w: Math.max(0, rx1 - rx0), h: Math.max(0, ry1 - ry0) }
}
