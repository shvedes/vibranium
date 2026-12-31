// Probe: the real ShellSocket and IpcRouter in an offscreen Quickshell.
// The owner is a plain JS object with constant closures; no feature singleton
// is constructed and no desktop shell starts. The Python half of the suite
// connects to the socket and drives the wire protocol.
import QtQuick
import Quickshell
import qs.common
import "common/text/IpcProtocol.js" as P

Item {
  id: probe
  width: 1
  height: 1

  property var _owner: ({ tag: "probe.socket" })
  property int _statusCalls: 0
  property int _pingCalls: 0
  property int _cancelCount: 0
  property var _settle: null

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }
  function frame(value) { return { v: 1, ok: true, data: value } }

  Component.onCompleted: {
    try {
      IpcRouter.register("watch", probe._owner, {
        "watch.ping": function () {
          probe._pingCalls++
          if (probe._pingCalls === 2)
            return probe.frame({ blob: "x".repeat(5 * 1024 * 1024) })
          return "pong"
        },
        "watch.status": function (args, ctx) {
          probe._statusCalls++
          if (probe._statusCalls === 1) {
            return JSON.stringify({ ok: true, state: "ready" })
          }
          if (probe._statusCalls === 2) {
            var token = ctx.pending(function () {
              probe._cancelCount++
              probe.kv("cancel.count", probe._cancelCount)
            })
            probe._settle = function () {
              ctx.progress(token, { step: 1 })
              ctx.settle(token, probe.frame({ state: "settled" }))
              probe.kv("pending.settled", true)
            }
            return "pending"
          }
          if (probe._statusCalls === 3) {
            var items = []
            var pad = "x".repeat(1024 * 1024)
            for (var i = 0; i < 5; i++) items.push({ id: "row-" + i, pad: pad })
            return probe.frame({ items: items, meta: { marker: "huge" } })
          }
          if (probe._statusCalls === 4) {
            ctx.pending(function () {
              probe._cancelCount++
              probe.kv("cancel.count", probe._cancelCount)
            })
            return "pending"
          }
          // Calls 5..68 stay pending so the client can exercise the
          // 64-outstanding limit and disconnect cancellation.
          ctx.pending(function () {
            probe._cancelCount++
            probe.kv("cancel.count", probe._cancelCount)
          })
          return "pending"
        }
      })
      console.log("##READY##")
    } catch (e) {
      probe.kv("probe.error", "" + (e && e.message ? e.message : e))
    }
  }

  ShellSocket { id: socket }

  Timer {
    interval: 100
    running: true
    repeat: true
    onTriggered: {
      if (probe._settle) {
        var settle = probe._settle
        probe._settle = null
        settle()
      }
    }
  }

  Timer {
    interval: 8000
    running: true
    onTriggered: console.log("##DONE##")
  }
}
