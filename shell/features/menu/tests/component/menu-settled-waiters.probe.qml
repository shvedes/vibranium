// Behavior probe for the compositor-free settled-waiter queue.
// No qs.features.menu singleton, no PanelWindow/OverlayWindow is loaded.
import QtQuick
import qs.features.menu

Item {
  id: probe
  width: 1
  height: 1

  property var fired: []
  property var currentRow: ({ ok: false, id: "row-1" })
  property bool signalReady: false

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  MenuSettledWaiters {
    id: waiters
    ready: probe.signalReady
    rowSource: () => probe.currentRow
  }

  function stage1() {
    kv("initialPending", waiters.waiters.length)
    kv("rowOkBlocked", waiters.rowOk())
    // Guard rejects the first row; it must stay queued across a ready edge.
    waiters.whenSettled(row => probe.fired.push("first:" + row.id),
                        row => row.ok === true)
    waiters.drain()
    kv("blockedFired", probe.fired.join(","))
    kv("blockedPending", waiters.waiters.length)

    // A second waiter sharing the same settled frame.
    waiters.whenSettled(row => probe.fired.push("second:" + row.id))
    probe.currentRow = { ok: true, id: "row-1" }
    probe.signalReady = true
    kv("drainedTogether", probe.fired.join(","))
    kv("pendingAfterDrain", waiters.waiters.length)
    Qt.callLater(stage2)
  }

  function stage2() {
    // A nested waiter queued by a waiter drains in the SAME call, and its
    // guard sees the row chosen by the outer callback (not a stale row).
    probe.fired = []
    waiters.whenSettled(row => {
      probe.fired.push("outer:" + row.id)
      probe.currentRow = { ok: true, id: "row-2" }
      waiters.whenSettled(r => probe.fired.push("nested:" + r.id),
                          r => r.id === "row-2")
    }, row => row.id === "row-1")
    waiters.drain()
    kv("nestedDrain", probe.fired.join(","))
    kv("nestedPending", waiters.waiters.length)

    // No row seats nothing.
    probe.currentRow = null
    waiters.whenSettled(row => probe.fired.push("never:" + row.id))
    waiters.drain()
    kv("noRowFired", probe.fired.join(","))
    kv("noRowPending", waiters.waiters.length)

    // Cancel drops all waiters on close.
    waiters.cancel()
    kv("cancelledPending", waiters.waiters.length)
    kv("cancelledRowOk", waiters.rowOk())
    console.log("##DONE##")
  }

  Component.onCompleted: {
    try { Qt.callLater(stage1) } catch (e) {
      kv("probe.error", e && e.message ? e.message : String(e))
      console.log("##DONE##")
    }
  }
}
