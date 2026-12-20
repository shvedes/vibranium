pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// One placeholder block in a loading skeleton: the tint and corner recipe
// every island and panel had spelled out per site, with the shared wave
// opt-in.
//
// SkeletonBar { width: 120 }
// SkeletonBar { width: 120; pulse: root.loading }
//
// The bar itself is static - it never animates. With `pulse` on, a soft
// gradient band sweeps through it from the one shared SkeletonWave
// front, clipped to the bar's own bounds: the highlight exists only
// where skeleton shapes are (a stencil over the placeholder block,
// never a wash over the page background), and aligned bars crest
// together as the front passes. The bar acquires the wave while its
// pulse runs and releases it again on destruction.
//
// Callers own the box (width, height, anchors, and any parent opacity); this
// primitive owns the color, the corner and the sweep. A site that fades the
// block as a whole - the system-updates handover - leaves `pulse` off and
// animates its wrap, so the two never write one opacity.
Rectangle {
  id: bar

  // Runs the shared skeleton sweep through this block.
  property bool pulse: false
  // Deprecated: the sweep front is scene-aligned, so bars no longer
  // need a row index to place them in the wave. Kept so existing
  // call sites keep compiling; ignored.
  property int pulseIndex: 0
  // Deprecated, likewise ignored (see pulseIndex).
  property int pulseOffset: 0
  // Tint strength of the block against foreground_1: the row's main line is
  // the default, a secondary line (or a glyph) passes its own.
  property real tint: 0.14
  // The block's static opacity. Islands that sit the placeholder under a
  // dimmer surface pass their own rather than fading the whole row.
  property real restingOpacity: 1

  implicitHeight: 8
  radius: RoundingPolicy.radius
  color: Ui.tint("foreground_1", bar.tint)
  // Static shapes: opacity never animates; only the band inside moves.
  opacity: bar.restingOpacity
  clip: true

  readonly property bool _waveOn: bar.pulse && MotionPolicy.enabled
  readonly property color _waveTint: Ui.solid("foreground_0")

  // The moving highlight: a soft band rotated 45 degrees to lie
  // along the wavefront, long enough to cover the bar's diagonal,
  // clipped to this bar and positioned by the shared front's
  // center point each frame.
  readonly property var _bandCenter: bar._waveOn
    ? SkeletonWave.bandCenterFor(bar) : ({ x: -9999, y: -9999 })

  Rectangle {
    id: waveBand

    width: SkeletonWave.bandW
    height: Math.sqrt(bar.width * bar.width + bar.height * bar.height)
      + SkeletonWave.bandW
    rotation: 45
    visible: bar._waveOn
    x: bar._bandCenter.x - width / 2
    y: bar._bandCenter.y - height / 2
    gradient: Gradient {
      orientation: Gradient.Horizontal

      GradientStop {
        position: 0
        color: Qt.rgba(bar._waveTint.r, bar._waveTint.g, bar._waveTint.b, 0)
      }
      GradientStop {
        position: 0.5
        color: Qt.rgba(bar._waveTint.r, bar._waveTint.g, bar._waveTint.b, 0.20)
      }
      GradientStop {
        position: 1
        color: Qt.rgba(bar._waveTint.r, bar._waveTint.g, bar._waveTint.b, 0)
      }
    }
  }

  property bool _waveHeld: false

  function _syncWave() {
    const want = bar.pulse && MotionPolicy.enabled
    if (want === bar._waveHeld)
      return
    bar._waveHeld = want
    if (want)
      SkeletonWave.acquire()
    else
      SkeletonWave.release()
  }

  onPulseChanged: bar._syncWave()
  Connections {
    target: MotionPolicy
    function onEnabledChanged() { bar._syncWave() }
  }
  Component.onCompleted: bar._syncWave()
  Component.onDestruction: {
    if (bar._waveHeld) {
      bar._waveHeld = false
      SkeletonWave.release()
    }
  }
}
