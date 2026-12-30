.pragma library

// Pure calculations for the Document Viewer sidebar. The sidebar root owns
// pagesModel, drag state, focus state and the shared scroll animation; the tab
// components bind to the sidebar and delegate their arithmetic here so the
// rules can be exercised in a plain JS VM without constructing QML.
// Geometry helpers are passed in by the caller because a .pragma library
// cannot import other scripts.

const DEFAULT_PREVIEW = { width: 595, height: 842 }

// In two-page view the focused entry is the whole spread: the highlight
// covers both page rows of the pair containing the current page.
function focusSpan(currentPage, pageCount, twoPageView) {
  const p = Math.max(0, Number(currentPage) || 0)
  const start = twoPageView === true ? p - (p % 2) : p
  const count = (twoPageView === true && start + 1 < (Number(pageCount) || 0)) ? 2 : 1
  return { start: start, count: count }
}

function isFocusPage(pageNo, span) {
  const p = Number(pageNo)
  return p >= span.start && p < span.start + span.count
}

function wheelDelta(event) {
  if (event === null || event === undefined) return 0
  const px = Number(event.pixelDelta.y) || 0
  const ag = Number(event.angleDelta.y) || 0
  if (px === 0 && ag === 0) return 0
  return px !== 0 ? px * 9.6 : ag * 5.7
}

// Compute the next scroll position for a wheel event. When the shared animation
// is already scrolling the same list, start from its pending target so rapid
// wheel ticks accumulate instead of fighting the running animation.
function scrollStep(list, event, animRunning, animTarget, animTo, scrollTarget) {
  const delta = wheelDelta(event)
  if (list === null || list === undefined || delta === 0) return null
  const maxY = Math.max(0, Number(list.contentHeight) - Number(list.height))
  const base = (animRunning && scrollTarget === list)
    ? Number(animTo) : Number(list.contentY)
  const target = Math.max(0, Math.min(maxY, base - delta))
  if (Math.abs(target - base) <= 0.01) return null
  return { from: Number(list.contentY), to: target }
}

function rowAtGlobalY(count, pitch, contentY, listTop, globalY) {
  if (count <= 0 || pitch <= 0) return -1
  const cy = Number(contentY) + (Number(globalY) - Number(listTop))
  return Math.max(0, Math.min(count - 1, Math.floor(cy / pitch)))
}

// Fit a rotated page preview inside a thumbnail box while keeping its aspect.
function previewGeometry(pageSizes, page, viewRotation, geo, boxW, boxH) {
  const sizes = pageSizes !== null && pageSizes !== undefined
    && typeof pageSizes.length === "number" ? pageSizes : []
  const p = Number(page)
  const ps = (p >= 0 && p < sizes.length && sizes[p]) ? sizes[p] : DEFAULT_PREVIEW
  const dims = geo.rotatedDims(Number(ps.width) || 595,
    Number(ps.height) || 842, viewRotation)
  const aspect = dims[1] > 0 ? dims[0] / dims[1] : 0.75
  const threshold = boxW / boxH
  return aspect >= threshold
    ? { w: boxW, h: Math.max(1, boxW / aspect) }
    : { w: Math.max(1, boxH * aspect), h: boxH }
}

function fieldLabel(widget) {
  const w = widget !== null && widget !== undefined ? widget : {}
  const name = String(w.name ?? "")
  return name !== "" ? name : ("Unnamed " + String(w.type ?? "field"))
}

function fieldSummary(widget) {
  const w = widget !== null && widget !== undefined ? widget : {}
  if (w.readonly === true) return "Read-only · " + String(w.type ?? "")
  if (w.checked === true) return "Checked"
  const v = String(w.value ?? "")
  return v !== "" ? v : String(w.type ?? "field")
}

function searchStatus(win) {
  if (win === null || win === undefined) return ""
  if (win.searching) return "Searching"
  if (win.searchMatches.length > 0) {
    const extra = win.searchTruncated ? "+" : ""
    const active = win.activeMatch >= 0
      ? " · " + (win.activeMatch + 1) : ""
    return win.searchCount + extra + " matches" + active
  }
  return String(win.searchQuery).trim() !== "" ? "No matches" : "Search this document"
}
