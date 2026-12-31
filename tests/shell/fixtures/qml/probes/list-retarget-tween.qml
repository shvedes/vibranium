// Probe: does mutating a running NumberAnimation's `to` retarget it?
//
// List.qml carries two contradictory claims about this. pursue (the
// open-slot pursuit) bends its running tween by writing scrollAnim.to
// mid-flight, while onContentHeightChanged says this engine captures a
// tween's endpoints at start, so mutating `to` is ignored and only a
// reseat (stop/restart via seatTo) bends the flight. Both cannot be
// right; this probe settles it empirically on the pinned Qt build.
//
// Leg A replicates pursue's exact pattern on an isolated
// contentY-like property: start 0 -> 100 (Linear, 800ms), then mid-flight
// write `to = 300` (guarded by the same >= 0.05 test pursue uses), and
// sample the value on Timer turns until the tween finishes. Landing on
// 300 means the mutation bends; landing on 100 means the endpoint was
// captured and the write was ignored; stopping short means it stops.
//
// Leg B is the reseat-bend alternative the other comment prescribes:
// mid-flight, re-arm from the CURRENT value to the new target and
// restart, with the remaining-duration pacing seatTo would derive.
// It must land on 300 if a reseat is a working retarget.
//
// Sampling is Timer-stepped (16ms) like probes/ui.qml, and the verdicts
// are read off the LANDED values, not off `to` read back mid-flight -
// the readback reports the property write, which is exactly the false
// evidence the captured-endpoint claim warns about.
import QtQuick
import Quickshell
import qs.common
import Vibranium.Common.Ui 1.0

Item {
  id: root
  width: 400
  height: 300

  property bool completed: false
  property int phase: 0
  property int turn: 0

  // Leg A state.
  property real aValue: 0
  property bool aFinished: false
  property bool aMutated: false
  property real aAtMutate: -1
  property real aToBefore: -1
  property real aToAfter: -1
  property var aSamples: []

  // Leg B state.
  property real bValue: 0
  property bool bFinished: false
  property bool bReseated: false
  property real bAtReseat: -1
  property var bSamples: []

  function kv(key, value) {
    console.log("##KV## " + key + "=" + value)
  }
  function round1(v) { return Math.round(v * 10) / 10 }

  Component.onCompleted: kv("probe.error", "none")

  // A contentY-like property on a plain holder, animated exactly the way
  // scrollAnim animates List._seatFrameY (target + property + from/to).
  Item { id: holderA; property real v: 0 }
  Item { id: holderB; property real v: 0 }

  NumberAnimation {
    id: animA
    target: holderA
    property: "v"
    from: 0
    to: 100
    duration: 800
    easing.type: Easing.Linear
    onFinished: root.aFinished = true
  }

  NumberAnimation {
    id: animB
    target: holderB
    property: "v"
    from: 0
    to: 100
    duration: 800
    easing.type: Easing.Linear
    onFinished: root.bFinished = true
  }

  function startA() {
    root.aValue = 0
    holderA.v = 0
    animA.from = 0
    animA.to = 100
    animA.duration = 800
    animA.easing.type = Easing.Linear
    animA.start()
    kv("a.start.value", round1(holderA.v))
    kv("a.start.to", animA.to)
    kv("a.start.running", animA.running)
  }

  // pursue's pattern verbatim: if |target - anim.to| >= 0.05, anim.to = target.
  function mutateA(target) {
    root.aAtMutate = holderA.v
    root.aToBefore = animA.to
    if (Math.abs(target - animA.to) >= 0.05) animA.to = target
    root.aToAfter = animA.to
    root.aMutated = true
    kv("a.mutate.atValue", round1(root.aAtMutate))
    kv("a.mutate.toBefore", root.aToBefore)
    kv("a.mutate.toAfter", root.aToAfter)
    kv("a.mutate.running", animA.running)
  }

  // seatTo's reseat: from the current position to the new target,
  // restarted, with the remaining proportion of the original duration.
  function reseatB(target) {
    root.bAtReseat = holderB.v
    const total = 800
    const elapsedFrac = total > 0 ? Math.min(1, holderB.v / 100) : 1
    animB.from = holderB.v
    animB.to = target
    animB.duration = Math.max(120, Math.round(total * (1 - elapsedFrac)))
    animB.restart()
    root.bReseated = true
    kv("b.reseat.atValue", round1(root.bAtReseat))
    kv("b.reseat.from", round1(animB.from))
    kv("b.reseat.to", animB.to)
    kv("b.reseat.duration", animB.duration)
    kv("b.reseat.running", animB.running)
  }

  function finishLegA() {
    kv("a.samples", root.aSamples.join(","))
    kv("a.final", round1(holderA.v))
    kv("a.finished", root.aFinished)
    kv("a.runningAtEnd", animA.running)
    const f = holderA.v
    kv("a.verdict", Math.abs(f - 300) < 0.5 ? "bends-to-new"
      : (Math.abs(f - 100) < 0.5 ? "continues-to-old" : "other-or-stopped"))
  }

  function finishLegB() {
    kv("b.samples", root.bSamples.join(","))
    kv("b.final", round1(holderB.v))
    kv("b.finished", root.bFinished)
    kv("b.runningAtEnd", animB.running)
    const f = holderB.v
    kv("b.verdict", Math.abs(f - 300) < 0.5 ? "bends-to-new"
      : (Math.abs(f - 100) < 0.5 ? "continues-to-old" : "other-or-stopped"))
  }

  Timer {
    interval: 16
    repeat: true
    running: !root.completed
    onTriggered: {
      root.turn++
      if (root.phase === 0) {
        // Leg A: start, then mutate `to` a few turns in (~80ms at 16ms,
        // value ~10 of 100 - unambiguously mid-flight).
        if (root.turn === 1) {
          root.startA()
          return
        }
        root.aSamples.push(round1(holderA.v))
        if (!root.aMutated && root.turn >= 6) {
          root.mutateA(300)
          return
        }
        if (root.aFinished || root.turn > 160) {
          root.finishLegA()
          root.phase = 1
          root.turn = 0
          holderB.v = 0
        }
        return
      }
      if (root.phase === 1) {
        // Leg B: same start, bent by reseat instead of mutation.
        if (root.turn === 1) {
          animB.from = 0
          animB.to = 100
          animB.duration = 800
          animB.easing.type = Easing.Linear
          animB.start()
          kv("b.start.to", animB.to)
          kv("b.start.running", animB.running)
          return
        }
        root.bSamples.push(round1(holderB.v))
        if (!root.bReseated && root.turn >= 6) {
          root.reseatB(300)
          return
        }
        if (root.bFinished || root.turn > 200) {
          root.finishLegB()
          root.phase = 2
          console.log("##DONE##")
          root.completed = true
        }
      }
    }
  }
}
