pragma ComponentBehavior: Bound

import QtQml

// Guarded one-shot waiters released on a settled frame. Compositor-free:
// the panel injects the live readiness derivation and the current-row
// source, and this object owns only the waiter queue and the drain rule.
//
// Quiet is one derivation of the live signals, and the target row is read
// inside that binding, so QML re-evaluates it on every motion edge and on
// the row's arrival (including guard properties that settle a frame after
// install). A waiter runs exactly once, on the first frame where both hold -
// no attempts, no deadline, no snapshots.
QtObject {
  id: root

  property var waiters: []
  property bool ready: false
  // Injected () => currentRow. Null while no row is seated.
  property var rowSource: null

  onReadyChanged: if (root.ready) root.drain()

  function currentRow() {
    return typeof root.rowSource === "function" ? root.rowSource() : null
  }

  function rowOk() {
    if (root.waiters.length === 0) return false
    const row = root.currentRow()
    if (!row) return false
    const w = root.waiters[0]
    return !w.guard || !!w.guard(row)
  }

  function drain() {
    // One settled frame can satisfy several waiters - a landing's own waiter
    // and the reveal-arm it queued after expanding. Releasing only the first
    // leaves the rest parked on a verdict that will not change again.
    while (root.waiters.length > 0 && root.ready) {
      const w = root.waiters[0]
      // Dropping the waiter first so the binding cannot re-enter on the same
      // frame; the row is captured before any callback can change the cursor.
      const row = root.currentRow()
      // A waiter queued by a waiter drains in the SAME call, before the ready
      // binding has re-evaluated its guard against the row the seat just
      // chose. Checking the guard here as well keeps that re-entrant drain
      // from consuming the waiter with a stale row and abandoning the landing
      // it was waiting for.
      if (!row || (w.guard && !w.guard(row))) return
      root.waiters = root.waiters.slice(1)
      w.fn(row)
    }
  }

  function whenSettled(fn, guard) {
    root.waiters = root.waiters.concat([{ fn: fn, guard: guard }])
    // A deferred drain lets the ready binding see the new waiter (and its
    // guard) before it decides anything; draining inline here let a nested
    // waiter run against the previous frame's cursor.
    Qt.callLater(root.drain)
  }

  function cancel() {
    root.waiters = []
  }
}
