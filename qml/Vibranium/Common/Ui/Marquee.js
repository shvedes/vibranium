// Shared marquee timing (qs.common.motion).
//
// A text row that scrolls measured its leg duration from the overflow in
// three places: the now-playing title/artist/album lines and the clipboard
// title. One leg is the time the text takes to travel its overflow at a
// fixed reading pace: strictly linear in the distance (duration =
// distance × PER_PIXEL_MS), so the pixels-per-second is the same for a
// short title and a long one. The previous base-plus-cap curve made long
// texts rush once the cap bit. A row handing its scroll back on a focus
// change covers the distance left at a fraction of the same linear pace,
// so an interrupted title parks promptly instead of replaying a full leg.
//
// Pure JS, no Qt imports: the arithmetic is unit-drivable.
.pragma library

var PER_PIXEL_MS = 24
var MIN_MS = 250
var RETURN_MIN_MS = 120
var ENDPOINT_PAUSE_MS = 400
var RETURN_FACTOR = 0.08

// Whether a clipped label has anything to reveal. Scrolling is an
// accessibility behavior, not decoration: the animation setting governs how
// the shell moves, not whether a title that does not fit can ever be read.
// Callers still apply their own "is this row visible" gate; this only answers
// the overflow question.
function scrollable(overflow) {
  const n = Number(overflow)
  return isFinite(n) && n > 0.5
}

// Milliseconds for one leg over `overflow` pixels: strictly linear in
// the distance, floored only so a sub-frame leg still reads as a glide
// rather than a snap. A non-finite or non-positive overflow uses the
// floor.
function legMs(overflow) {
  let n = Number(overflow)
  if (!isFinite(n) || n <= 0) return MIN_MS
  return Math.max(MIN_MS, Math.round(n * PER_PIXEL_MS))
}

// Milliseconds for a handed-back label to cover `distance` pixels: the
// same linear pace at RETURN_FACTOR of the cost, floored so even a
// near-head handback glides instead of snapping.
function returnMs(distance) {
  let n = Number(distance)
  if (!isFinite(n) || n <= 0) return RETURN_MIN_MS
  return Math.max(RETURN_MIN_MS, Math.round(n * PER_PIXEL_MS * RETURN_FACTOR))
}

// Milliseconds a row dwells at each end of its travel before reversing. One
// published value: every marquee keeps the same beat without copying a literal.
function endpointPauseMs() {
  return ENDPOINT_PAUSE_MS
}

if (typeof module !== "undefined") {
  module.exports = {
    PER_PIXEL_MS: PER_PIXEL_MS,
    MIN_MS: MIN_MS,
    RETURN_MIN_MS: RETURN_MIN_MS,
    ENDPOINT_PAUSE_MS: ENDPOINT_PAUSE_MS,
    RETURN_FACTOR: RETURN_FACTOR,
    scrollable: scrollable,
    legMs: legMs,
    returnMs: returnMs,
    endpointPauseMs: endpointPauseMs
  }
}
