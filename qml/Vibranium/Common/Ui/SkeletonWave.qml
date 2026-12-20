pragma Singleton
pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// SkeletonWave - ONE light sweep shared by every pulsing skeleton in
// the shell.
//
// The skeleton shapes themselves are static. What moves is a single
// wavefront — a 45-degree line entering from the top-left corner and
// traveling toward the bottom-right at the shared `phase`; each
// SkeletonBar clips a soft gradient band, rotated to lie along that
// front, to its own bounds and positions it from bandCenterFor, so
// the highlight exists only where skeleton shapes are - a stencil
// sweep over the placeholder block, never a wash over the page
// background - and every bar agrees on one front because there is
// only one clock.
// (The previous per-bar opacity pulse is gone: bars no longer
// breathe individually, and rows can no longer drift out of step.)
//
// Reference-counted like PlaybackClock: a pulsing SkeletonBar acquires
// the wave while its pulse runs and releases it again on destruction,
// so nothing animates while no skeleton is on screen.
QtObject {
  id: root

  // One full top-left-to-bottom-right sweep across the span.
  readonly property int cycleMs: MotionPolicy.scaled(1500)
  // Scene-space period of the front, in diagonal (x+y) px: the
  // crest line repeats every span along the diagonal coordinate, so
  // bars anywhere in a window are lit as the front passes them
  // however large the surface is.
  readonly property int sweepSpan: 1800
  // Width of the soft highlight band inside each bar.
  readonly property int bandW: 140

  // The one animated progress value every skeleton reads (0..1 over
  // one sweep).
  property real phase: 0

  property int _holders: 0
  readonly property bool active: root._holders > 0

  function acquire(): bool {
    root._holders++
    return true
  }

  function release(): bool {
    if (root._holders <= 0)
      return false
    root._holders--
    return true
  }

  // Center point, in `item`'s local coordinates, of the wave band
  // right now. The front is the 45-degree scene line X+Y = F(phase);
  // in local coordinates that line is x+y = D, with D the front's
  // diagonal coordinate folded into this item's span, so every bar
  // on the same diagonal crests together as one front. The center
  // is D's line projected through the item's center. Re-evaluated
  // every frame via the phase binding; mapToItem keeps it correct
  // under scrolling and relayout.
  function bandCenterFor(item) {
    if (item === null || item === undefined)
      return { x: -9999, y: -9999 }
    const origin = item.mapToItem(null, 0, 0)
    let d = (root.phase * root.sweepSpan - (origin.x + origin.y))
      % root.sweepSpan
    if (d < 0)
      d += root.sweepSpan
    const drift = (d - (item.width + item.height) / 2) / 2
    return { x: item.width / 2 + drift, y: item.height / 2 + drift }
  }

  // A plain QtObject declares its non-visual children through an explicit
  // default property (the QS Singleton this replaces provided one).
  default property list<QtObject> _owned: [
    NumberAnimation {
      target: root
      property: "phase"
      from: 0
      to: 1
      duration: root.cycleMs
      loops: Animation.Infinite
      running: root.active && MotionPolicy.enabled
    }
  ]
}
