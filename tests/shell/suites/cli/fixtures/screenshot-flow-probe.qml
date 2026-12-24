// Probe: ScreenshotsProxy translation with a fake vb-core-screenshot
// (FAKE_SS_BIN from the suite env). The real binary is exercised by
// the suite's own binary cases; here the binary only records argv and
// answers canned --json/exit codes (FAKE_SS_MODE), so every assertion
// is about the proxy's translation and settlement. The picker visit
// is driven through the real AnnotationActions singleton with a stub
// controller handler.

import QtQuick
import Quickshell
import qs.common

Item {
  id: root

  width: 1
  height: 1

  property string error: ""
  property var _pApp: null
  property var _pAnn: null
  property var _stubCalls: []
  property int _ticks: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function planArgv(proxy, target, flags, sub, name, cfg) {
    return proxy.capturePlan(target, flags, sub, name, cfg).argv.slice(1).join(" ")
  }

  function planLine(plan) {
    return plan.argv.slice(1).join(" ")
  }

  function driveSync(comp) {
    const fakeBin = String(Quickshell.env("FAKE_SS_BIN") ?? "")
    const cfgSave = { saveToDisk: true, autoAnnotate: false }
    const cfgAuto = { saveToDisk: true, autoAnnotate: true }
    const cfgNoSave = { saveToDisk: false, autoAnnotate: false }
    const common = { binary: fakeBin, focusedOutputName: "eDP-1", screenOverride: ({ name: "eDP-1" }) }
    root._pApp = comp.createObject(root, Object.assign({ deliveryConfigOverride: cfgSave }, common))
    root._pAnn = comp.createObject(root, Object.assign({ deliveryConfigOverride: cfgAuto }, common))
    const pQ = comp.createObject(root, Object.assign({ deliveryConfigOverride: cfgSave }, common))
    if (!root._pApp || !root._pAnn || !pQ) throw new Error("proxy createObject failed")

    // Pure translation table.
    kv("plan.screen", root.planArgv(root._pApp, "screen", [], "", "eDP-1", cfgSave))
    kv("plan.region", root.planArgv(root._pApp, "region", ["copy"], "", "", cfgSave))
    kv("plan.window", root.planArgv(root._pApp, "window", [], "", "", cfgSave))
    kv("plan.windowCurrent", root.planArgv(root._pApp, "window", ["plain", "save"], "current", "", cfgSave))
    kv("plan.plainSave.annotate", root._pApp.capturePlan("screen", ["plain", "save"], "", "eDP-1", cfgAuto).annotate)
    kv("plan.autoAnnotate.annotate", root._pApp.capturePlan("screen", [], "", "eDP-1", cfgAuto).annotate)
    kv("plan.autoAnnotate.argv", root.planArgv(root._pApp, "screen", [], "", "eDP-1", cfgAuto))
    kv("plan.noSave.argv", root.planArgv(root._pApp, "screen", [], "", "eDP-1", cfgNoSave))
    kv("plan.picker.save", root.planLine(root._pApp.pickerDeliveryPlan(cfgSave)))
    kv("plan.picker.auto", root.planLine(root._pApp.pickerDeliveryPlan(cfgAuto)))
    kv("plan.picker.noSave", root.planLine(root._pApp.pickerDeliveryPlan(cfgNoSave)))
    kv("plan.badSub.error", root._pApp.capturePlan("screen", [], "current", "eDP-1", cfgSave).error)
    kv("plan.screenNoName.error", root._pApp.capturePlan("screen", [], "", "", cfgSave).error)

    // Pure exit mapping.
    const okJson = "{\"outcome\":\"success\",\"verb\":\"region\",\"paths\":[\"/x/a.png\"],\"clipboard\":true,\"annotated\":false}"
    const e0 = root._pApp.exitReply(0, okJson, "")
    kv("exit0.code", e0.code); kv("exit0.reply", e0.reply); kv("exit0.paths", e0.paths.join(","))
    const e1 = root._pApp.exitReply(1, "", "error: cancelled: user cancelled\n")
    kv("exit1.code", e1.code); kv("exit1.reply", e1.reply); kv("exit1.clientRc", e1.clientRc)
    const e2 = root._pApp.exitReply(2, "", "error: unsupported: portal unavailable\n")
    kv("exit2.code", e2.code); kv("exit2.reply", e2.reply)
    const e3 = root._pApp.exitReply(3, "", "error: capture: no output\n")
    kv("exit3.code", e3.code); kv("exit3.reply", e3.reply); kv("exit3.clientRc", e3.clientRc)
    const e4 = root._pApp.exitReply(4, "", "error: clipboard: offer declined\n")
    kv("exit4.code", e4.code); kv("exit4.reply", e4.reply)

    // Picker visit ownership through AnnotationActions. The settled shot
    // carries the final PNG the picker already cropped; the proxy delivers
    // it over stdin instead of asking the binary to capture again.
    const handler = (cmd) => { root._stubCalls.push(String(cmd.code)); return cmd.code === "open" }
    const adopted = AnnotationActions.adopt(handler)
    kv("picker.adopted", adopted)
    kv("picker.open.reply", root._pApp.pickerVerb())
    kv("picker.open.id", root._pApp._pickerRequest)
    kv("picker.toggle.reply", root._pApp.pickerVerb())
    kv("picker.toggle.id", root._pApp._pickerRequest)
    kv("picker.reopen.reply", root._pApp.pickerVerb())
    const liveId = root._pApp._pickerRequest
    const pngData = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    AnnotationActions.settle(liveId, {
      code: "regionShot", x: 10, y: 20, w: 100, h: 80, png: pngData
    })
    kv("picker.settled.id", root._pApp._pickerRequest)
    kv("picker.stub.calls", root._stubCalls.join(","))
    AnnotationActions.release(handler)

    // Status and ping in app mode.
    kv("status.screenshot", JSON.parse(root._pApp.statusVerb()).screenshot)
    kv("ping.reply", root._pApp.pingVerb())

    // Quiesce: latch refuses new work while set.
    const q = pQ.quiesceVerb()
    kv("quiesce.ok", q.ok); kv("quiesce.quiesced", q.data.quiesced); kv("quiesce.sha256", q.data.sha256)
    kv("quiesce.capture.reply", pQ.captureVerb("screen", [], ""))
    kv("quiesce.picker.reply", pQ.pickerVerb())
    const u = pQ.unquiesceVerb()
    kv("unquiesce.quiesced", u.data.quiesced)

    // App-mode captures spawn the fake binary now; settlement is polled
    // by the wait timer below (the verb reply itself is synchronous).
    kv("app.screen.syncReply", root._pApp.captureVerb("screen", [], ""))
    kv("app.region.syncReply", root._pApp.captureVerb("region", ["copy"], ""))
    kv("app.windowCurrent.syncReply", root._pApp.captureVerb("window", ["plain", "save"], "current"))
    kv("app.window.syncReply", root._pApp.captureVerb("window", [], ""))
    kv("app.ann.syncReply", root._pAnn.captureVerb("screen", [], ""))
  }

  function settle() {
    kv("app.lastResult.exitCode", root._pApp._lastResult ? root._pApp._lastResult.exitCode : "none")
    kv("app.lastResult.code", root._pApp._lastResult ? root._pApp._lastResult.code : "none")
    kv("app.lastResult.reply", root._pApp._lastResult ? root._pApp._lastResult.reply : "none")
    kv("app.lastPath", root._pApp._appLastPath)
    kv("app.ann.lastPath", root._pAnn._appLastPath)
    kv("app.probeState", root._pApp._probeState)
    kv("app.settledCount", root._pApp._settledCount)
  }

  function finish() {
    kv("probe.error", root.error)
    console.log("##DONE##")
  }

  Timer {
    id: waitTimer
    interval: 120
    repeat: true
    onTriggered: {
      root._ticks++
      // _pApp settles: one picker delivery + 4 direct captures = 5.
      // _pAnn settles its one auto-annotate capture.
      const done = root._pApp && root._pAnn
        && root._pApp._settledCount >= 5 && root._pAnn._settledCount >= 1
      if (done) {
        waitTimer.stop()
        try { root.settle() } catch (e) { root.error = String(e && e.message ? e.message : e) }
        root.finish()
      } else if (root._ticks > 60) {
        waitTimer.stop()
        root.error = "settlement timeout"
        try { root.settle() } catch (e) { }
        root.finish()
      }
    }
  }

  Component.onCompleted: {
    const comp = Qt.createComponent(Qt.resolvedUrl("services/screenshots/ScreenshotsProxy.qml"))
    const start = () => {
      try {
        root.driveSync(comp)
        waitTimer.start()
      } catch (e) {
        root.error = String(e && e.message ? e.message : e)
        root.finish()
      }
    }
    if (comp.status === Component.Ready) start()
    else comp.statusChanged.connect(() => {
      if (comp.status === Component.Ready) start()
      else if (comp.status === Component.Error) {
        root.error = comp.errorString()
        root.finish()
      }
    })
  }
}
