.pragma library

// Pure navigation and layout geometry for the Document Viewer window.
// The window holder remains the single owner of currentPage, pageTops,
// pageLefts, zoom, viewRotation and layout transition state; these functions
// only compute values from explicit arguments so they can be exercised in a
// plain JS VM without constructing QML. Geometry helpers from
// DocumentViewerGeometry.js and clamp from DocumentViewerUtils.js are passed
// in by the caller because a .pragma library cannot import other scripts.

const PAGE_GAP = 24
const PAGE_MARGIN = 12
const VISIBLE_MARGIN = 520
const DEFAULT_PAGE = { width: 612, height: 792 }

function isList(v) {
  return v !== null && v !== undefined && typeof v.length === "number"
}

function pageSizeAt(pageSizes, page) {
  const p = Number(page)
  const sizes = isList(pageSizes) ? pageSizes : []
  return (p >= 0 && p < sizes.length && sizes[p]) ? sizes[p] : DEFAULT_PAGE
}

// Display size of one page in pixels at the given zoom and view rotation.
function pageDisplaySize(page, pageSizes, viewRotation, zoomValue, geo) {
  const ps = pageSizeAt(pageSizes, page)
  const dims = geo.rotatedDims(Number(ps.width) || 612, Number(ps.height) || 792,
    viewRotation)
  const z = Number(zoomValue) || 1
  return {
    w: Math.max(1, dims[0] * z),
    h: Math.max(1, dims[1] * z)
  }
}

// Layout rectangle of a page slot: 12 px visual margin above/below plus the
// 24 px inter-page gap are accounted for in h so hit testing and overlays
// stay aligned with the page surface.
function layoutRectForPage(page, tops, lefts, pageSizes, viewRotation, zoomValue, geo) {
  if (!isList(tops) || !isList(lefts)) return null
  const p = Number(page)
  if (!isFinite(p) || p < 0 || p >= tops.length || p >= lefts.length)
    return null
  const top = Number(tops[p])
  const left = Number(lefts[p])
  if (!isFinite(top) || !isFinite(left)) return null
  const dim = pageDisplaySize(p, pageSizes, viewRotation, zoomValue, geo)
  return { x: left, y: top, w: dim.w, h: dim.h + PAGE_GAP }
}

// Position and top-left scale of a page slot during a two-page transition.
// The slot keeps its target size (so text, overlays and canvases are not
// resized/repainted every frame); only its position and scale interpolate.
function visualTransform(to, from, progress, clamp) {
  if (to === null || to === undefined) return null
  if (from === null || from === undefined)
    return { x: to.x, y: to.y, sx: 1, sy: 1 }
  const t = clamp(Number(progress) || 0, 0, 1)
  const pageToH = Math.max(1, to.h - PAGE_GAP)
  const pageFromH = Math.max(1, from.h - PAGE_GAP)
  const sy = (pageFromH + (pageToH - pageFromH) * t) / pageToH
  const sx = (from.w + (to.w - from.w) * t) / Math.max(1, to.w)
  return {
    x: from.x + (to.x - from.x) * t,
    // The slot has a 12 px margin above and below the page surface; keep
    // that margin visually constant while the page scales around its top.
    y: from.y + (to.y - from.y) * t + PAGE_MARGIN * (1 - sy),
    sx: sx,
    sy: sy
  }
}

// Reading position derived from the viewport center. In two-page view, pick
// the column whose horizontal center is closest; ties favor the current page
// so scrolling does not flicker between adjacent pages.
function currentPageFromScroll(tops, lefts, probeY, viewCx, pageCount,
  twoPageView, currentPage, pageSizes, viewRotation, zoom, geo, clamp) {
  const n = Number(pageCount) || 0
  if (n <= 0 || !isList(tops) || tops.length !== n) return null
  let lo = 0
  let hi = n - 1
  let idx = 0
  while (lo <= hi) {
    const mid = (lo + hi) >> 1
    const top = Number(tops[mid] ?? 0)
    if (top <= probeY) {
      idx = mid
      lo = mid + 1
    } else {
      hi = mid - 1
    }
  }
  idx = clamp(idx, 0, n - 1)
  if (twoPageView === true && isList(lefts) && lefts.length === n) {
    const top0 = Number(tops[idx] ?? 0)
    let first = idx
    while (first > 0 && Math.abs(Number(tops[first - 1] ?? 0) - top0) < 0.5) first--
    let last = idx
    while (last + 1 < n && Math.abs(Number(tops[last + 1] ?? 0) - top0) < 0.5) last++
    let best = first
    let bestDist = Infinity
    for (let i = first; i <= last; i++) {
      const dim = pageDisplaySize(i, pageSizes, viewRotation, zoom, geo)
      const cx = Number(lefts[i]) + dim.w / 2
      const d = Math.abs(cx - viewCx)
      if (d < bestDist - 0.5) {
        bestDist = d
        best = i
      } else if (Math.abs(d - bestDist) <= 0.5 && i === currentPage) {
        best = i
      }
    }
    idx = best
  }
  return idx
}

// Page indices whose slots intersect the visible viewport plus a generous
// pre-render margin on both sides. Returns null when tops are not yet synced.
function visiblePagesAt(tops, pageSizes, contentY, viewHeight, pageCount,
  viewRotation, zoom, geo) {
  const n = Number(pageCount) || 0
  if (n <= 0) return []
  if (!isList(tops) || tops.length !== n) return null
  const cy = Number(contentY) || 0
  const viewTop = Math.max(0, cy - VISIBLE_MARGIN)
  const viewBottom = cy + (Number(viewHeight) || 0) + VISIBLE_MARGIN
  const z = Math.max(0.05, Number(zoom) || 0)
  const rot = geo.normRot(viewRotation)
  function pageHeight(i) {
    const ps = pageSizeAt(pageSizes, i)
    const h = (rot === 90 || rot === 270)
      ? Number(ps.width) || 612 : Number(ps.height) || 792
    return Math.max(1, h * z)
  }
  let lo = 0
  let hi = tops.length - 1
  let base = 0
  while (lo <= hi) {
    const mid = (lo + hi) >> 1
    if (Number(tops[mid] ?? 0) <= viewTop) {
      base = mid
      lo = mid + 1
    } else {
      hi = mid - 1
    }
  }
  let first = Math.max(0, base - 1)
  while (first < n
         && Number(tops[first] ?? 0) + pageHeight(first) + PAGE_GAP < viewTop) {
    first++
  }
  let last = first
  while (last < n && Number(tops[last] ?? 0) <= viewBottom)
    last++
  const next = []
  for (let i = first; i < last && i < n; i++)
    next.push(i)
  return next
}
