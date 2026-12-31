pragma ComponentBehavior: Bound

// qmllint disable unqualified missing-property
import QtQml
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.common
import "../../common/text/IpcProtocol.js" as Protocol
import Vibranium.Common.Ui 1.0

// Screenshot proxy: the
// `screenshots` unit and the sole owner of the screenshots router
// registration. Each verb execs `vb-core-screenshot` (VB_SCREENSHOT_BIN or
// PATH lookup) detached through Exec.runJob; annotation goes to the
// Media Player over org.vibranium.Annotation1. The shell picker is a
// visit this proxy owns through AnnotationActions: the picker captures
// one frozen frame, cuts the chosen PNG from that frame and sends it to
// the binary over stdin for delivery, never a live recapture.
//
// Seams for the headless suite (production defaults stay inert):
// `binary` (argv0), `focusedOutputName` and
// `deliveryConfigOverride` replace the real environment, screen and
// settings reads when set.
QtObject {
  id: root

  property var boot: null
  readonly property string tag: "screenshots"
  property string binary: ""
  property string focusedOutputName: ""
  property var screenOverride: null
  property var deliveryConfigOverride: null

  property bool _quiesced: false
  property bool _registered: false
  property int _running: 0
  property int _settledCount: 0
  property string _appLastPath: ""
  property string _probeState: "unknown"
  property var _lastResult: null
  property int _pickerRequest: 0

  // True while the picker visit or a capture job is live; the privacy
  // overlay hides its dots behind it.
  readonly property bool windowCaptureActive: root._pickerRequest !== 0 || root._running > 0

  function _binaryPath() {
    if (root.binary !== "") return root.binary
    const fromEnv = String(Quickshell.env("VB_SCREENSHOT_BIN") ?? "")
    return fromEnv !== "" ? fromEnv : "vb-core-screenshot"
  }

  // Unit hooks (generated ServicesHandlers calls these on this object).
  function resolve() { }
  function ready() { return root._registered === true }

  function _flagSet(flags) {
    const set = { plain: false, copy: false, save: false }
    if (flags !== null && typeof flags === "object" && !Array.isArray(flags)) {
      set.plain = flags.plain === true
      set.copy = flags.copy === true
      set.save = flags.save === true
      return set
    }
    const list = Array.isArray(flags) ? flags : String(flags || "").split(/\s+/).filter(v => v !== "")
    for (let i = 0; i < list.length; i++)
      if (Object.prototype.hasOwnProperty.call(set, String(list[i]))) set[String(list[i])] = true
    return set
  }

  function _deliveryConfig() {
    if (root.deliveryConfigOverride !== null && root.deliveryConfigOverride !== undefined)
      return root.deliveryConfigOverride
    const raw = String(Settings.value("shell.screenshots.fileType") ?? "png").trim().toLowerCase()
    const fileType = (raw === "jpeg" || raw === "jpg") ? "jpeg" : "png"
    return {
      saveToDisk: Settings.value("shell.screenshots.saveToDisk") !== false,
      autoAnnotate: Settings.value("shell.screenshots.autoAnnotate") === true,
      fileType: fileType
    }
  }

  // Pure translation: capture arguments -> vb-core-screenshot argv. The
  // binary always copies to the clipboard; plain suppresses only the
  // annotation; save forces a file.
  function capturePlan(target, flags, sub, outputName, config) {
    const set = root._flagSet(flags)
    const cfg = config || root._deliveryConfig()
    const failure = (error) => ({ argv: [], annotate: false, save: false, error: error })
    if (sub !== undefined && sub !== null && sub !== "" && target !== "window")
      return failure("error: 'current' is only valid with window")
    const annotate = set.plain !== true && cfg.autoAnnotate === true
    const save = set.save === true || annotate || cfg.saveToDisk === true
    const argv = [root._binaryPath()]
    const fileType = (cfg && (cfg.fileType === "jpeg" || cfg.fileType === "jpg")) ? "jpeg" : "png"
    if (target === "screen") {
      if (!outputName) return failure("error: capture refused")
      argv.push("--output", String(outputName))
    } else if (target === "region") {
      argv.push("--region")
    } else if (target === "window") {
      argv.push(sub === "current" ? "--window=active" : "--window=pick")
    } else {
      return failure("error: unknown capture target")
    }
    if (annotate)
      argv.push("--annotate")
    if (fileType === "jpeg")
      argv.push("--file-type", "jpeg")
    argv.push(save ? "--save" : "--no-save", "--clipboard", "--json")
    return { argv: argv, annotate: annotate, save: save, error: "" }
  }

  // Pure reply mapping: binary exit/stdout/stderr -> reply string,
  // protocol code and the vb-shell client RC for this route (usage
  // family 2, everything else 1; RC 4 is the tools-pick path only,
  // src/commands/vb-shell write_error).
  function exitReply(code, stdoutText, stderrText) {
    const c = Number(code)
    if (c === 0) {
      let paths = []
      try {
        const first = String(stdoutText || "").trim().split("\n")[0]
        const parsed = JSON.parse(first)
        if (parsed && Array.isArray(parsed.paths)) paths = parsed.paths.map(v => String(v))
      } catch (e) { paths = [] }
      return { reply: "ok", code: "ok", clientRc: 0, paths: paths }
    }
    const detail = String(stderrText || "").trim().split("\n")[0].replace(/^error:\s*/, "")
    if (c === 1) return { reply: "refused: capture cancelled", code: "refused", clientRc: 1, paths: [] }
    if (c === 2) return { reply: "unavailable: " + (detail || "capture unsupported"), code: "unavailable", clientRc: 1, paths: [] }
    if (c === 4) return { reply: "unavailable: " + (detail || "capture delivery failed"), code: "unavailable", clientRc: 1, paths: [] }
    return { reply: "error: capture failed", code: "invalid-argument", clientRc: 2, paths: [] }
  }

  function _focusedOutput() {
    if (root.focusedOutputName !== "") return root.focusedOutputName
    const named = (s) => (s && s.name ? String(s.name) : "")
    try {
      const focused = named(Hyprland.focusedMonitor)
      if (focused !== "") return focused
    } catch (e) { }
    try { return named(Ui.primaryScreen) } catch (e) { return "" }
  }

  function _targetScreen() {
    if (root.screenOverride !== null && root.screenOverride !== undefined)
      return root.screenOverride
    try {
      const focused = Hyprland.focusedMonitor
      if (focused !== null && focused !== undefined) {
        const screens = Ui.validScreens || []
        for (let i = 0; i < screens.length; i++) {
          const m = Hyprland.monitorFor(screens[i])
          if (m !== null && m !== undefined && Number(m.id) === Number(focused.id))
            return screens[i]
        }
      }
    } catch (e) { }
    try { return Ui.primaryScreen } catch (e) { return null }
  }

  function _captureSettled(plan, result) {
    root._settledCount++
    const mapped = root.exitReply(result ? result.exitCode : -1,
      result ? result.stdout : "", result ? result.stderr : "")
    root._lastResult = { exitCode: Number(result ? result.exitCode : -1),
      reply: mapped.reply, code: mapped.code, paths: mapped.paths }
    if (Number(result ? result.exitCode : -1) !== 0) return mapped.reply
    const savedPath = mapped.paths.length > 0 ? mapped.paths[0] : ""
    root._appLastPath = plan.save ? savedPath : ""
    return mapped.reply
  }

  function _spawnCapture(plan, stdinData) {
    root._running++
    const options = {
      timeoutMs: 180000,
      onFinished: (result) => { root._running--; root._captureSettled(plan, result) },
      onFailed: () => {
        root._running--
        root._settledCount++
        root._lastResult = { exitCode: -1, reply: "error: capture failed", code: "invalid-argument", paths: [] }
      }
    }
    if (typeof stdinData === "string") {
      options.stdinMode = "write-only"
      options.stdinWriter = () => stdinData
    }
    const job = Exec.runJob(plan.argv, "screenshots", options)
    if (job === null) { root._running--; return false }
    return true
  }

  // The capture verbs reply when the flow opens: the binary result
  // lands in _captureSettled (last path, status), not in this
  // synchronous reply.
  function captureVerb(target, flags, sub) {
    if (root._quiesced) return "error: capture refused"
    const plan = root.capturePlan(target, flags, sub, root._focusedOutput())
    if (plan.error) return plan.error
    return root._spawnCapture(plan) ? "ok" : "error: capture refused"
  }

  // Delivery-only plan for a shell-picked shot: the picker already cut the
  // final PNG from its frozen frame and the data URL arrives on stdin. The
  // binary runs the same save, clipboard, annotation and JSON rules as a
  // direct capture and never captures again.
  function pickerDeliveryPlan(config) {
    const cfg = config || root._deliveryConfig()
    const annotate = cfg.autoAnnotate === true
    const save = annotate || cfg.saveToDisk === true
    const argv = [root._binaryPath(), "--from-stdin"]
    if (annotate)
      argv.push("--annotate")
    const fileType = (cfg && (cfg.fileType === "jpeg" || cfg.fileType === "jpg")) ? "jpeg" : "png"
    if (fileType === "jpeg")
      argv.push("--file-type", "jpeg")
    argv.push(save ? "--save" : "--no-save", "--clipboard", "--json")
    return { argv: argv, annotate: annotate, save: save, error: "" }
  }

  function _deliverPicked(outcome) {
    const png = String(outcome.png ?? "")
    if (!png.startsWith("data:image/png;base64,")) return false
    const plan = root.pickerDeliveryPlan()
    if (plan.error) return false
    return root._spawnCapture(plan, png + "\n")
  }

  // The picker is a toggle: a second call dismisses the live visit.
  // Otherwise this proxy owns the visit and sends its final PNG to
  // delivery.
  function pickerVerb() {
    if (root._quiesced) return "error: picker unavailable"
    if (root._pickerRequest !== 0) {
      AnnotationActions.close(root._pickerRequest)
      root._pickerRequest = 0
      return "ok"
    }
    const screen = root._targetScreen()
    if (screen === null || screen === undefined) return "error: picker unavailable"
    const opened = AnnotationActions.request("picker", { screen: screen })
    if (!opened.ok) return "error: picker unavailable"
    root._pickerRequest = opened.id
    try { Hyprland.refreshToplevels() } catch (e) { }
    return "ok"
  }

  function _pickerOutcome(id, outcome) {
    if (id !== root._pickerRequest) return
    root._pickerRequest = 0
    // The visit is over whatever the outcome: close the view before
    // handling it, so no exclusive surface outlives its answer. A
    // settled id refuses every later settle, so a view left mapped
    // here could never be dismissed again (Esc/right-click included).
    AnnotationActions.close(id)
    const code = String(outcome.code)
    if (code === "chosen" || code === "regionShot" || code === "windowShot") {
      root._deliverPicked(outcome)
    }
    // cancelled / closed / failed: nothing to capture or deliver.
  }

  property Connections _pickerWatch: Connections {
    target: AnnotationActions
    function onSettled(id, outcome) { root._pickerOutcome(id, outcome) }
  }

  function annotateVerb(path) {
    if (root._quiesced) return "error: nothing to annotate"
    const target = String(path || root._appLastPath || "")
    if (target === "" || !target.startsWith("/")) return "error: nothing to annotate"
    const requestId = "proxy-" + Date.now()
    const launched = Exec.detached(["busctl", "--user", "call",
      "org.vibranium.MediaPlayer", "/org/vibranium/MediaPlayer",
      "org.vibranium.Annotation1", "Begin", "sss", requestId, target, ""])
    return launched ? "ok" : "error: nothing to annotate"
  }

  function lastVerb() {
    return root._appLastPath
  }

  function statusVerb() {
    return JSON.stringify({ unit: "screenshots", busy: root._running > 0 || root._pickerRequest !== 0,
      fileType: (String(Settings.value("shell.screenshots.fileType") ?? "png").trim().toLowerCase() === "jpeg"
        || String(Settings.value("shell.screenshots.fileType") ?? "png").trim().toLowerCase() === "jpg")
        ? "jpeg" : "png", lastPath: root._appLastPath,
      quiesced: root._quiesced, screenshot: "app" })
  }

  function _kickProbe() {
    if (root._probeState === "running") return
    root._probeState = "running"
    const job = Exec.runJob([root._binaryPath(), "--probe"], "screenshots:probe", {
      timeoutMs: 8000,
      onFinished: (result) => { root._probeState = Number(result.exitCode) === 0 ? "ok" : "failed" },
      onFailed: () => { root._probeState = "failed" }
    })
    if (job === null) root._probeState = "failed"
  }

  function pingVerb() {
    if (root._probeState === "failed")
      return "unavailable: vb-core-screenshot probe failed"
    return "pong"
  }

  // Quiesce is a proxy latch: it refuses new binary spawns and picker
  // visits until unquiesced. No committed file exists on this side, so
  // the hash is null.
  function _quiesceCall(q) {
    root._quiesced = q
    return Protocol.ok({ quiesced: q, sha256: null }, { kind: "record" })
  }

  function quiesceVerb() { return root._quiesceCall(true) }
  function unquiesceVerb() { return root._quiesceCall(false) }

  function _registerRouter() {
    const registered = IpcRouter.register("screenshots", root, {
      "screenshots.capture": function (a) {
        return root.captureVerb(a.TARGET, a.flags || [], String(a.SUBTARGET ?? ""))
      },
      "screenshots.picker": function () { return root.pickerVerb() },
      "screenshots.annotate": function (a) { return root.annotateVerb(a.path) },
      "screenshots.last": function () { return root.lastVerb() },
      "screenshots.status": function () { return root.statusVerb() },
      "screenshots.ping": function () { return root.pingVerb() },
      "screenshots.quiesce": function () { return root.quiesceVerb() },
      "screenshots.unquiesce": function () { return root.unquiesceVerb() }
    })
    root._registered = registered === true
    return root._registered
  }

  Component.onCompleted: {
    root._registerRouter()
    root._kickProbe()
  }

  Component.onDestruction: {
    IpcRouter.unregister("screenshots", root)
    ProcessRegistry.cancelOwner("screenshots")
    ProcessRegistry.cancelOwner("screenshots:probe")
  }
}
