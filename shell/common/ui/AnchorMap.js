.pragma library

// Cross-window anchor mapping for surface-backed popup hosts.
//
// One convention, shared by ContextMenuSurface, IslandHost and the bar's
// ToolTipHost: a popup parked on its own surface reads the anchor's
// UNTRANSFORMED box in the anchor window's content coordinates. The mapped
// point is the anchor's parent origin plus its own x/y, taken through
// `parent.mapToItem(targetContent, item.x, item.y)`; width/height are the
// anchor's own, unscaled.
//
// The anchor's own scale/rotation/transformOrigin are deliberately excluded
// from that mapping: a press-scale on a bar module must not shift the park
// of the tooltip, island or menu that module lent its anchor to. Transforms
// ABOVE the anchor (its parent chain up to the target content item) are not
// excluded - mapToItem applies them, so a scaled or scrolled ancestor still
// moves the anchor, as it should.
//
// Live tracking follows ToolTip.qml's _watchPosition: `mapToItem` reads
// ancestor geometry internally, which a binding cannot see, so watch() and
// watchKey() read exactly that dependency set on the anchor and each
// ancestor up to (excluding) `stop`: x, y, width, height, scale, rotation
// and transformOrigin. Called from a binding, those reads subscribe the
// binding to a scroll, a layout move or a moving dock even when the
// anchor's own x/y are unchanged. watchKey() encodes the same reads as a
// string for imperative hosts (positionCard/place), whose trigger is a
// property change rather than a binding re-evaluation: encoding each value
// (instead of summing) keeps distinct geometries from colliding.
//
// Null in, null out: a missing anchor/target, a non-finite geometry read or
// a throwing mapToItem (a destroyed anchor) all yield null, so each caller
// keeps its own fallback instead of parking on a stale or partial rect.

function watch(item, stop) {
  for (let ancestor = item; ancestor !== null && ancestor !== undefined
    && ancestor !== stop; ancestor = ancestor.parent) {
    // transformOrigin is an enumeration (Item.TopLeft, Item.Center, ...),
    // read as the scalar itself, exactly as ToolTip._watchPosition does:
    // expanding it as a point would read undefined members and poison
    // the sum to NaN on every real Item.
    const geometry = ancestor.x + ancestor.y + ancestor.width + ancestor.height
      + ancestor.scale + ancestor.rotation + ancestor.transformOrigin
    if (!Number.isFinite(geometry)) return false
  }
  return true
}

function watchKey(item, stop) {
  let key = ""
  for (let ancestor = item; ancestor !== null && ancestor !== undefined
    && ancestor !== stop; ancestor = ancestor.parent) {
    key += ancestor.x + "," + ancestor.y + "," + ancestor.width + ","
      + ancestor.height + "," + ancestor.scale + "," + ancestor.rotation
      + "," + ancestor.transformOrigin + ";"
  }
  return key
}

// The anchor's untransformed rect in `target` (the other window's
// contentItem) coordinates: { x, y, width, height }, or null when it cannot
// be mapped. Callers that park against a bar strip override y/height with
// the strip's own edge and height, as they did with the inline copies.
function mappedRect(item, target) {
  if (item === null || item === undefined
    || target === null || target === undefined) return null
  try {
    if (!watch(item, target)) return null
    const point = item.parent !== null && item.parent !== undefined
      ? item.parent.mapToItem(target, item.x, item.y)
      : item.mapToItem(target, 0, 0)
    if (point === null || point === undefined
      || !Number.isFinite(point.x) || !Number.isFinite(point.y)) return null
    return { x: point.x, y: point.y, width: item.width, height: item.height }
  } catch (e) {
    return null
  }
}
