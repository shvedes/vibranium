// Probe: move views registered while the URL-loaded bar runtime is still
// constructing are handed to it on attach, so the drag proxy can find its
// per-monitor bar window.
import QtQuick
import Quickshell
import qs.features.bar.control

Item {
  id: probe
  width: 1
  height: 1

  property var first: ({ moveRegistrationKey: "HDMI-1" })
  property var second: ({ moveRegistrationKey: "DP-2" })
  property var runtime: ({
    moveViewsRevision: 0,
    seen: [],
    cancelCalls: [],
    moveOwner: null,
    registerMoveView: function(view) {
      this.seen.push(view.moveRegistrationKey)
      this.moveViewsRevision++
    },
    unregisterMoveView: function(view) {
      this.seen.push("-" + view.moveRegistrationKey)
      this.moveViewsRevision++
    },
    moveViewFor: function(screen) { return screen.name === "HDMI-1" ? probe.first : null },
    cancelBarMove: function(owner) {
      this.cancelCalls.push(owner === undefined ? "all" : owner.moveRegistrationKey)
      if (owner !== undefined && this.moveOwner !== owner) return false
      this.moveOwner = null
      return true
    }
  })

  function kv(key, value) { console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n")) }
  function show(key, value) { kv(key, JSON.stringify(value)) }

  Component.onCompleted: {
    kv("probe.error", "")
    try { run() } catch (e) { kv("probe.error", "" + (e && e.message ? e.message : e)) }
    console.log("##DONE##")
  }

  function run() {
    kv("noRuntimeAtStart", BarControl.runtime === null)

    // BarView delegates complete before BarRuntime's own onCompleted attaches
    // this seat, so the first registrations have to be held.
    BarControl.registerMoveView(probe.first)
    BarControl.registerMoveView(probe.second)
    BarControl.unregisterMoveView(probe.first)
    kv("heldCount", BarControl._pendingMoveViews.length)

    BarControl.attachRuntime(probe.runtime, 7)
    show("replayed", probe.runtime.seen)
    kv("revisionBumped", probe.runtime.moveViewsRevision === 1)
    kv("heldCleared", BarControl._pendingMoveViews.length === 0)
    kv("lookupForwards", BarControl.moveViewFor({ name: "HDMI-1" }) === probe.first)

    // A registration after attach goes straight through, no buffering.
    BarControl.registerMoveView({ moveRegistrationKey: "late-view" })
    show("lateDirect", probe.runtime.seen)

    // A proxy cancels only its own gesture: the owner argument must reach
    // the runtime, not be dropped by the facade.
    probe.runtime.moveOwner = probe.first
    BarControl.cancelBarMove(probe.second)
    kv("otherProxyCannotCancel", probe.runtime.moveOwner === probe.first)
    BarControl.cancelBarMove(probe.first)
    kv("ownerCanCancel", probe.runtime.moveOwner === null)
    show("cancelCalls", probe.runtime.cancelCalls)
  }
}
