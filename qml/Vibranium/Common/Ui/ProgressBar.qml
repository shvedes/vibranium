pragma ComponentBehavior: Bound

import QtQuick
import "../Core/math/Range.js" as Range
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Linear progress bar. Determinate mode fills toward `value` (0-100) with
// an eased glide so fast update streams read as one sweep; indeterminate
// mode slides a fixed-width block back and forth.
//
// The native control is not behind this one, and the measurement says
// why. QtQuick.Controls maps from/to/value onto a read-only `position` the
// same way `ratio` does here: against a 0..100 range the values 0, 50 and
// 150 read back 0, 0.5 and 1 with the value clamped, so the range
// arithmetic is not what this wrapper is for. `position` is read-only and
// does not move when `indeterminate` is set - under Basic, under the
// platform default and under Fusion alike - because the busy motion
// belongs to the style's own contentItem, which the track, the fill and the
// empty-dim tokens replace wholesale. The sweep that `visible` and
// `animationsEnabled` gate, the `glideMs` a sender-streamed bar retunes,
// and the left-anchored horizontal fill stay here, and the property names
// every consumer assigns stay the same.
Rectangle {
  id: root

  property real value: 0
  property bool indeterminate: false
  // Fill accent; defaults to theme accent.
  property color fillColor: VbContext.theme.color("accent")
  // Empty bars dim by default so a spawned 0% bar does not shout;
  // consumers rendering an always-visible track turn this off.
  property bool dimWhenEmpty: true
  // Determinate fill glide duration - sender-streamed bars tune this
  // down so repeated hints retarget quickly.
  property int glideMs: Ui.normalMs
  // Kill switch: disables the fill glide and the indeterminate sweep;
  // the fill still jumps to the target and the sweep halts. Defaults to
  // the global motion policy so standalone consumers off the menu (the
  // calendar's year bar, the network island's speed bars) honour it too.
  // An explicit assignment replaces this binding, so OSDCard, VolumeSlider,
  // NotificationCard and the menu Entry keep their own gates unchanged.
  property bool animationsEnabled: MotionPolicy.enabled

  // Indeterminate sweep: one token for the full left-right-left period, so
  // both legs derive their clock from it instead of each carrying a copy.
  // The default follows the motion pace; a caller's explicit override is
  // taken as written.
  property int sweepMs: MotionPolicy.scaled(1800)
  readonly property int sweepLegMs: sweepMs / 2
  // The block is this share of the track. The travel derives from the live
  // width, so a resized card sweeps the new distance on its next leg.
  readonly property real blockWidthRatio: 0.3
  readonly property real sweepDistance: Math.max(0, root.width - root.width * root.blockWidthRatio)
  // `on x` registers the group as a property value source, not a QObject data
  // child, so a probe cannot reach the legs by objectName. This handle is
  // read-only and mirrors the `slides` handle on SlideSwap.
  // probe hook: sweepLegs -> read by ui.qml for sweep leg timing; inert in production
  readonly property var sweepLegs: [sweepOut, sweepBack]

  // The sweep's `running` is imperative, not bound: calling restart on a
  // bound `running` drops the binding, which would leave the block sweeping
  // after indeterminate/visible/animationsEnabled go false. One sync point
  // keeps the gate and the restart on the same path.
  function _syncSweep(): void {
    const run = root.indeterminate && root.visible && root.animationsEnabled
    if (run) {
      if (!sweepAnim.running) sweepAnim.start()
    } else if (sweepAnim.running) {
      sweepAnim.stop()
    }
  }

  implicitWidth: 160
  height: 6
  clip: true
  color: VbContext.theme.color("background_2")
  radius: RoundingPolicy.radius
  opacity: root.indeterminate || !root.dimWhenEmpty || root.ratio > 0 ? 1 : 0.4

  readonly property real clamped: Range.clamp(root.value, 0, 100)
  readonly property real ratio: root.clamped / 100

  // The fraction the fill is DRAWN at: the reported level, except while a
  // level change is gliding toward it.
  //
  // The glide lives on this number rather than on the fill's own width,
  // because that width is geometry as much as level. A bar handed a level in
  // the pass that builds its card - or one whose level arrives a turn later,
  // which is every notification delegate, since `modelData` and the entry's
  // snapshot land after the card completes - would otherwise sweep in from an
  // empty track: an animation of the bar APPEARING, not of the level moving.
  // Geometry now follows this fraction, so a bar that is laid out late, or a
  // card that is built before its snapshot, is already at its level the first
  // time it is drawn. A re-show at a new level is the host's call (OSD asks
  // for it with `fillSnap`).
  property real shownRatio: root.ratio

  // Whether the level's glide is armed.
  //
  // Once, at the bar's first presented frame. Until then the Behavior below
  // is disabled and shownRatio follows its ratio binding directly, so a
  // level handed in at construction - or a turn later, which is every
  // notification delegate, since `modelData` and the entry's snapshot land
  // after the card completes - is already at its final value on the first
  // frame instead of sweeping in from an empty track. Everything after
  // that frame - a streamed volume, a download's progress - is a level
  // CHANGE and glides.
  //
  // The edge is the first frame tick, not a deferred turn: a callLater
  // armed at completion guessed that one turn clears the creation turn,
  // while a frame that has not presented yet has by definition not shown
  // the empty track to anyone. The gate is the frame rather than the
  // level, as before: a bar that appears empty (a 0% download, an idle
  // mixer channel) is placed all the same, and its first move must glide
  // like any other. A bar in a surface that never renders simply never
  // arms and keeps snapping to its level, which is the safe side.
  property bool placed: false

  FrameAnimation {
    running: !root.placed
    onTriggered: root.placed = true
  }

  onWidthChanged: if (sweepAnim.running) sweepAnim.restart()
  onIndeterminateChanged: root._syncSweep()
  onVisibleChanged: root._syncSweep()
  onAnimationsEnabledChanged: root._syncSweep()
  Component.onCompleted: root._syncSweep()

  Behavior on shownRatio {
    enabled: root.animationsEnabled && root.placed
    Glide { ms: root.glideMs }
  }

  Rectangle {
    id: fill

    anchors.left: parent.left
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    visible: !root.indeterminate
    width: parent.width * root.shownRatio
    color: root.fillColor
    radius: RoundingPolicy.radius

    // Focus vibrancy (menu range/progress rows swap fillColor on
    // selection) fades instead of snapping while animations run.
    Behavior on color {
      enabled: root.animationsEnabled
      ColorAnim { ms: Ui.fastMs }
    }

    // The gliding fill, per frame. The tween itself is on `shownRatio` (see
    // the root), which is what makes a level change animate while a
    // placement - or a late layout - does not.
  }

  Rectangle {
    id: block

    visible: root.indeterminate
    width: parent.width * root.blockWidthRatio
    height: parent.height
    color: root.fillColor
    radius: RoundingPolicy.radius

    SequentialAnimation on x {
      id: sweepAnim
      loops: Animation.Infinite

      NumberAnimation {
        id: sweepOut
        from: 0
        to: root.sweepDistance
        duration: root.sweepLegMs
        easing.type: Easing.InOutSine
      }
      NumberAnimation {
        id: sweepBack
        from: root.sweepDistance
        to: 0
        duration: root.sweepLegMs
        easing.type: Easing.InOutSine
      }
    }

    // The block sliding, per frame, for the same reason the fill's width is:
    // the frame loop is the only thing that produces the intermediate x.
  }
}
