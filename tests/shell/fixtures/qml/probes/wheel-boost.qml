// Probe: src/ui-kit/Vibranium/Common/Ui/WheelBoost.qml wheel intake - mouse detents keep
// their tweened step, while touchpad / high-resolution streams travel
// by their angle delta instead of their literal pixel delta.
//
// Event shapes mirror what Qt delivers on Wayland:
// - discrete wheel: angleDelta = -120 per notch, pixelDelta = the
//   compositor's ~15 surface units of axis travel beside it.
// - touchpad finger stroke: no discrete steps, so Qt synthesizes
//   angleDelta = 12 * axis travel beside pixelDelta = axis travel
//   (surface units, not screen pixels).
// - high-resolution wheel: fractional angleDelta (e.g. -30) beside a
//   few surface units of pixelDelta.
//
// Offscreen has no synthesised compositor input, so the probe calls
// the handler's own wheelDelta() conversion and feeds the result
// through its scrollBy() application path against a real Flickable,
// exactly what onWheel does with a delivered event. The kinetic
// section instead drives handleWheel() with phase-carrying frames
// (ScrollUpdate strokes on a timer, then the ScrollEnd edge) so the
// velocity sampler and the glide launch run as delivered.

import QtQuick
import Quickshell
import qs.common
import Vibranium.Common.Ui 1.0

Item {
  id: probe

  width: 400
  height: 300
  property int phase: 0
  property int ticks: 0
  property real notchImmediate: -1
  property int padCount: 0
  property bool padFast: true
  property bool padStarted: false
  property real padFromY: 0
  property real padTargetY: 0
  property bool padMidDone: false

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function approx(a, b) {
    return Math.abs(Number(a) - Number(b)) < 0.51
  }

  function apply(fake) {
    const t = boost.wheelDelta(fake)
    return boost.scrollBy(10, 10, t.dy, t.dx, t.direct)
  }

  function reset() {
    boost.cancelScroll(flick)
    flick.contentX = 0
    flick.contentY = 0
  }

  Flickable {
    id: flick

    width: 400
    height: 300
    contentWidth: 2000
    contentHeight: 5000
    interactive: false
  }

  WheelBoost {
    id: boost

    scrollTarget: flick
    step: 144
  }

  // Drives one timed finger stroke into handleWheel (phase 2
  // frames), then the phase 3 end edge. 25ms frames of the fast
  // stroke travel 43.2px each (~1700px/s sampled); the slow stroke
  // travels 2.4px each (~100px/s, under the glide threshold).
  Timer {
    id: padTimer

    interval: 25
    repeat: true
    running: false

    onTriggered: {
      try {
        if (++probe.padCount > 8) {
          stop()
          return
        }
        boost.handleWheel({ phase: 2, x: 10, y: 10, modifiers: 0,
          angleDelta: { x: 0, y: probe.padFast ? -36 : -2 },
          pixelDelta: { x: 0, y: probe.padFast ? -3 : 0 },
          accepted: false })
        if (probe.padCount < 6) return
        stop()
        const end = { phase: 3, x: 10, y: 10, modifiers: 0,
          angleDelta: { x: 0, y: 0 }, pixelDelta: { x: 0, y: 0 },
          accepted: false }
        if (probe.padFast) {
          probe.padFromY = flick.contentY
          boost.handleWheel(end)
          probe.kv("pad.endAccepted", end.accepted)
          probe.kv("pad.animRunning", boost.scrollAnimY.running)
          probe.padTargetY = boost.scrollAnimY.to
          const dist = Math.abs(probe.padTargetY - probe.padFromY)
          const dur = boost.scrollAnimY.duration
          const derivedV = dur > 0 ? (2 * dist) / (dur / 1000) : 0
          probe.kv("pad.velY", Math.round(derivedV))
          probe.kv("pad.velInRange", derivedV > 1000 && derivedV < 2200)
          const expectedTo = Math.min(4700,
            probe.padFromY + (derivedV * derivedV) / (2 * boost._padDecel))
          probe.kv("pad.targetMatches",
            probe.approx(probe.padTargetY, expectedTo))
          const expectedDur = Math.round(
            Math.sqrt(2 * dist / boost._padDecel) * 1000)
          probe.kv("pad.durationMatches",
            dur > 0 && Math.abs(dur - expectedDur) <= 2)
          probe.kv("pad.easingOutQuad",
            boost.scrollAnimY.easing.type === Easing.OutQuad)
          probe.phase = 4
        } else {
          boost.handleWheel(end)
          probe.kv("slow.animRunning", boost.scrollAnimY.running)
          probe.phase = 7
        }
      } catch (e) {
        probe.kv("probe.error", "padTimer: " + (e && e.message ? e.message : e))
        stop()
        stateTimer.stop()
        console.log("##DONE##")
      }
    }
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    MotionPolicy.debugForceOn = true
    stateTimer.start()
  }

  Timer {
    id: stateTimer

    interval: 120
    repeat: true
    running: false

    onTriggered: {
      try {
        if (++probe.ticks > 170) {
          probe.kv("probe.error", "timeout in phase " + probe.phase)
          stateTimer.stop()
          console.log("##DONE##")
          return
        }
        if (probe.phase === 0) {
          // --- mouse detent: unchanged travel, still tweened ---
          let t = boost.wheelDelta({ angleDelta: { x: 0, y: -120 },
            pixelDelta: { x: 0, y: -15 } })
          probe.kv("notch.dy", Math.round(t.dy))
          probe.kv("notch.direct", t.direct)
          // token-pixel shape still reads the angle, never the pixel
          t = boost.wheelDelta({ angleDelta: { x: 0, y: -240 },
            pixelDelta: { x: 0, y: -30 } })
          probe.kv("doubleNotch.dy", Math.round(t.dy))
          probe.kv("doubleNotch.direct", t.direct)
          // --- touchpad stroke frame: angle-scaled, direct ---
          t = boost.wheelDelta({ angleDelta: { x: 0, y: -36 },
            pixelDelta: { x: 0, y: -3 } })
          probe.kv("padFrame.dyX10", Math.round(t.dy * 10))
          probe.kv("padFrame.direct", t.direct)
          // slow stroke frame whose pixel delta truncated to zero
          t = boost.wheelDelta({ angleDelta: { x: 0, y: -7 },
            pixelDelta: { x: 0, y: 0 } })
          probe.kv("padSlow.dyX10", Math.round(t.dy * 10))
          probe.kv("padSlow.direct", t.direct)
          // --- high-resolution wheel quarter notch ---
          t = boost.wheelDelta({ angleDelta: { x: 0, y: -30 },
            pixelDelta: { x: 0, y: -4 } })
          probe.kv("hires.dy", Math.round(t.dy))
          probe.kv("hires.direct", t.direct)
          // --- pixel-only fallback stays literal ---
          t = boost.wheelDelta({ angleDelta: { x: 0, y: 0 },
            pixelDelta: { x: 0, y: -5 } })
          probe.kv("pixelOnly.dy", Math.round(t.dy))
          probe.kv("pixelOnly.direct", t.direct)
          // --- zero event (scroll begin/end frames) ---
          t = boost.wheelDelta({ angleDelta: { x: 0, y: 0 },
            pixelDelta: { x: 0, y: 0 } })
          probe.kv("zero.dy", t.dy)
          probe.kv("zero.dx", t.dx)
          // --- per-surface speed scaling, then the <= 0 fallback ---
          boost.speed = 0.7
          t = boost.wheelDelta({ angleDelta: { x: 0, y: -36 },
            pixelDelta: { x: 0, y: -3 } })
          probe.kv("speed07.dyX100", Math.round(t.dy * 100))
          boost.speed = 0
          t = boost.wheelDelta({ angleDelta: { x: 0, y: -36 },
            pixelDelta: { x: 0, y: -3 } })
          probe.kv("speed0.dyX10", Math.round(t.dy * 10))
          boost.speed = 1
          // --- horizontal axis and its own step ---
          boost.stepX = 72
          t = boost.wheelDelta({ angleDelta: { x: -120, y: 0 },
            pixelDelta: { x: -15, y: 0 } })
          probe.kv("hNotch.dx", Math.round(t.dx))
          probe.kv("hNotch.direct", t.direct)
          boost.stepX = -1
          // --- compact-list vertical-to-horizontal walk ---
          boost.verticalToHorizontal = true
          t = boost.wheelDelta({ angleDelta: { x: 0, y: -36 },
            pixelDelta: { x: 0, y: -3 } })
          probe.kv("walk.dy", t.dy)
          probe.kv("walk.dxX10", Math.round(t.dx * 10))
          boost.verticalToHorizontal = false
          probe.phase = 1
          return
        }
        if (probe.phase === 1) {
          // --- a touchpad stroke lands in content pixels, at once ---
          probe.reset()
          for (let i = 0; i < 10; i++)
            probe.apply({ angleDelta: { x: 0, y: -36 },
              pixelDelta: { x: 0, y: -3 } })
          probe.kv("stroke.contentY", Math.round(flick.contentY))
          // the same stroke read literally would have moved 30px
          probe.kv("stroke.beatsLiteralPixel", flick.contentY > 400)
          // --- mouse notch tweens to its step, no instant jump ---
          probe.reset()
          probe.apply({ angleDelta: { x: 0, y: -120 },
            pixelDelta: { x: 0, y: -15 } })
          probe.notchImmediate = flick.contentY
          probe.kv("mf.notchImmediate", Math.round(probe.notchImmediate))
          probe.kv("mf.notchAnimates", boost.scrollAnimY.running)
          probe.kv("mf.notchTarget", Math.round(boost.scrollAnimY.to))
          probe.phase = 2
          return
        }
        if (probe.phase === 2) {
          if (flick.contentY < 143.5) return
          probe.kv("mf.notchSettled", Math.round(flick.contentY))
          // --- pixel-only frame through the application path ---
          probe.reset()
          probe.apply({ angleDelta: { x: 0, y: 0 }, pixelDelta: { x: 0, y: -5 } })
          probe.kv("pixelOnly.contentY", Math.round(flick.contentY))
          // --- clamping at the far edge ---
          flick.contentY = 5000
          probe.apply({ angleDelta: { x: 0, y: -36 },
            pixelDelta: { x: 0, y: -3 } })
          probe.kv("edge.clamped", Math.round(flick.contentY))
          // --- wheel up reverses a touchpad stroke ---
          probe.reset()
          flick.contentY = 200
          probe.apply({ angleDelta: { x: 0, y: 36 },
            pixelDelta: { x: 0, y: 3 } })
          probe.kv("padUp.contentY", Math.round(flick.contentY))
          probe.phase = 3
          return
        }
        if (probe.phase === 3) {
          if (probe.padStarted) return
          probe.padStarted = true
          probe.reset()
          flick.contentY = 1000
          probe.padCount = 0
          probe.padFast = true
          padTimer.start()
          return
        }
        if (probe.phase === 4) {
          if (!probe.padMidDone && boost.scrollAnimY.running
              && flick.contentY > probe.padFromY + 20) {
            probe.padMidDone = true
            probe.kv("pad.midBetween",
              flick.contentY < probe.padTargetY - 5)
          }
          if (boost.scrollAnimY.running) return
          if (!probe.approx(flick.contentY, probe.padTargetY)) return
          probe.kv("pad.settledY", Math.round(flick.contentY))
          probe.kv("pad.settledMatchesY",
            probe.approx(flick.contentY, probe.padTargetY))
          // --- motion disabled: direct travel, no sampler, no glide ---
          MotionPolicy.debugForceOn = false
          MotionPolicy.debugDisabled = true
          probe.reset()
          flick.contentY = 1000
          for (let i = 0; i < 6; i++)
            boost.handleWheel({ phase: 2, x: 10, y: 10, modifiers: 0,
              angleDelta: { x: 0, y: -36 }, pixelDelta: { x: 0, y: -3 },
              accepted: false })
          boost.handleWheel({ phase: 3, x: 10, y: 10, modifiers: 0,
            angleDelta: { x: 0, y: 0 }, pixelDelta: { x: 0, y: 0 },
            accepted: false })
          probe.kv("motionOff.animRunning", boost.scrollAnimY.running)
          probe.kv("motionOff.contentY", Math.round(flick.contentY))
          probe.kv("motionOff.samples", boost._padSamples.length)
          MotionPolicy.debugDisabled = false
          MotionPolicy.debugForceOn = true
          // --- a detent keeps its tween across a stroke end edge ---
          probe.reset()
          boost.handleWheel({ phase: 0, x: 10, y: 10, modifiers: 0,
            angleDelta: { x: 0, y: -120 }, pixelDelta: { x: 0, y: -15 },
            accepted: false })
          const detentLive = boost.scrollAnimY.running
            && probe.approx(boost.scrollAnimY.to, 144)
          boost.handleWheel({ phase: 3, x: 10, y: 10, modifiers: 0,
            angleDelta: { x: 0, y: 0 }, pixelDelta: { x: 0, y: 0 },
            accepted: false })
          probe.kv("detentEnd.kept", detentLive
            && boost.scrollAnimY.running
            && probe.approx(boost.scrollAnimY.to, 144))
          // --- a slow stroke ends without a glide ---
          probe.reset()
          flick.contentY = 1000
          probe.padCount = 0
          probe.padFast = false
          probe.phase = 6
          padTimer.start()
          return
        }
        if (probe.phase === 6) return
        if (probe.phase === 7) {
          probe.kv("probe.error", "")
          stateTimer.stop()
          console.log("##DONE##")
        }
      } catch (e) {
        probe.kv("probe.error", "phase " + probe.phase + ": "
          + (e && e.message ? e.message : e))
        stateTimer.stop()
        console.log("##DONE##")
      }
    }
  }
}
