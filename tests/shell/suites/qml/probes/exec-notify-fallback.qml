// Probe: Exec.notify when the notifications unit is not registered.
//
// This imports only qs.common, so no Notifications singleton exists and
// Registry.call("notifications", ...) answers null - the boot, gated-out and
// early-start case the fallback exists for. The suite puts a recording
// notify-send first on PATH; this probe asserts the argv Exec builds, and the
// suite asserts the stub actually ran with it.
//
// A Process is destroyed by Exec once its exited handler runs, so the probe
// reads `command` synchronously (before the child can exit) and never touches
// the object again. The 250ms wait is only there to let every stub append its
// line before ##DONE##.
import QtQuick
import qs.common

Item {
  id: probe
  width: 1
  height: 1

  property var procs: []
  property string err: ""

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  Component.onCompleted: {
    try {
      probe.kv("fallback.unregistered", Registry.call("notifications", "send", { summary: "x" }) === null)
      const p1 = Exec.notify("Fallback one", "")
      const p2 = Exec.notify("Fallback two", "body text", {
        app: "Probe",
        urgency: "critical",
        replaceId: 7,
        timeoutMs: 0
      })
      const p3 = Exec.notifyStatus("Status", "line")
      probe.procs = [p1, p2, p3]
      probe.kv("fallback.kind", (p1 !== null && typeof p1 === "object") + "," + (typeof p1.command === "object"))
      probe.kv("fallback.command.1", p1.command.join("|"))
      probe.kv("fallback.command.2", p2.command.join("|"))
      probe.kv("fallback.command.3", p3.command.join("|"))
    } catch (e) {
      probe.err = "" + (e && e.message ? e.message : e)
    }
    wait.start()
  }

  Timer {
    id: wait
    interval: 250
    repeat: false
    onTriggered: {
      probe.kv("probe.error", probe.err)
      console.log("##DONE##")
    }
  }
}
