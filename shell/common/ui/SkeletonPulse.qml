pragma ComponentBehavior: Bound

import QtQuick
import qs.common

// The placeholder pulse for sites hosted inside their own animation: dim,
// up to full, dim again, forever, with the rows offset from each other so
// a nearby set of placeholders travels instead of blinking as one block.
//
// SkeletonBar no longer runs this per bar - its shapes are static and
// the shared SkeletonWave front sweeps a clipped highlight band over
// them instead, so bars spawned at different moments still move as one
// wave and never drift. This fragment remains
// for the sites that must hand control back at a cycle boundary (the
// NowPlaying cover flash) and for whole-surface washes; the trailing
// pause below keeps every index on the same total period, so staggered
// rows stay in step cycle after cycle instead of re-phasing each loop.
//
// Declared as `SequentialAnimation on opacity` inside the target, so the
// target owns the animation - including its `running` gate - and the
// primitive only supplies the shape. The caller must AND the gate with
// MotionPolicy.enabled (`running: root.loading && MotionPolicy.enabled`):
// the durations below are pace-scaled via scaled() but never zeroed when
// motion is off, so an ungated fragment would keep pulsing against the
// policy. SkeletonBar applies that gate inside the primitive for its own
// pulse; every direct consumer owns it at its declaration:
//
//   SequentialAnimation on opacity {
//     running: root.loading
//     SkeletonPulse { index: row.index }
//   }
//
// The cadence lives here because thirty call sites across three islands had
// each written it out, in two dialects: the bluetooth and network copies
// guarded the index through `Number(x) || 0` and floored the result, the
// the updates copy did neither, so an undefined index produced a NaN
// duration there. Both read as the same numbers because they were meant to
// be the same animation.
SequentialAnimation {
  id: root

  // Row position within the placeholder block. Drives the stagger; 0 for a
  // lone placeholder.
  property int index: 0
  // Extra offset inside the cycle, for a variant that must not sit on top
  // of the row it follows. Applied before the modulo, so an offset larger
  // than the cycle wraps rather than stalling.
  property int offset: 0

  // One cadence for every skeleton in the shell. A site tunes its place in
  // the block with `index`/`offset`, never with its own numbers. The pace
  // scales the whole cadence together, so the stagger stays proportional.
  readonly property int stepMs: MotionPolicy.scaled(90)
  readonly property int cycleMs: MotionPolicy.scaled(320)
  readonly property int fadeMs: MotionPolicy.scaled(750)
  readonly property real lowOpacity: Ui.dimmedOpacity

  // A non-integer or absent index is a zero, not a NaN duration: this runs
  // on a Repeater delegate where `index` is the one thing that may not be
  // there yet.
  readonly property real _slot: Number(root.index) || 0
  readonly property int _delay: Math.max(0, (root._slot * root.stepMs + root.offset) % root.cycleMs)

  loops: Animation.Infinite

  PauseAnimation { duration: root._delay }
  NumberAnimation { to: 1.0; duration: root.fadeMs; easing.type: Easing.InOutQuad }
  NumberAnimation { to: root.lowOpacity; duration: root.fadeMs; easing.type: Easing.InOutQuad }
  // The leading pause is inside the loop, so without this pad every
  // index ran a different period (delay + 2*fade) and staggered rows
  // drifted out of step within a few cycles. Padding each cycle back
  // up to cycleMs + 2*fade makes the period one number for all rows;
  // the pad sits at the trough, where the block already rests.
  PauseAnimation { duration: root.cycleMs - root._delay }
}
