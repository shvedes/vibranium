pragma Singleton
pragma ComponentBehavior: Bound

// Standalone region picker. Capture flows and any other feature ask this
// service for the region view; the public CLI `pick` is one consumer of the
// same slot. The service owns the request id and hands in-process outcomes
// (including the grab handle a crop needs) to the flow that opened it, while
// the gateway projects only x/y/w/h to callers outside the shell.
//
// One request is live at a time. A public pick answers {pending:true} until the
// overlay settles; the socket pushes the rectangle, or a cancelled outcome as
// a bare RC 1. The synchronous IpcHandler path keeps polling. No view or handle
// crosses the public boundary.
//
// The public pick also drives the seeded screenshot flow:
// `--mode=region` with `--freeze=<absolute-png>` opens the seeded region
// selector over that already-captured frame, `--mode=window` opens the
// native window selector and adds the toplevel `address`, and
// `--mode=output` answers the chosen output `name` at once. `--outputs=
// <json>` (an array of {name,...} output records) selects the shell screen
// by output name, falling back to the primary screen. With no freeze/mode
// words the legacy live region pick is byte-identical to before.
import QtQuick
import Quickshell
import qs.common
import "../../common/text/IpcProtocol.js" as Protocol
import Vibranium.Common.Ui 1.0

Singleton {
  id: root

  readonly property string tag: "tools"

  property int _request: 0
  property var _outcome: null
  property bool _public: false
  property ShellScreen _publicScreen: null
  property string _publicMode: "region"
  property int _publicFrameW: 0
  property int _publicFrameH: 0
  property var _freezePending: null
  property int _freezeSeq: 0
  property var _pending: []

  Component.onCompleted: {
    IpcRouter.register("tools", root, {
      "tools.picker.pick": function (_, ctx) {
        return root._pick(ctx.words || [], ctx)
      },
      "tools.picker.stop": function () { return root._stop() },
      "tools.ping": function () { return Protocol.ok("pong") },
      "tools.status": function () {
        return Protocol.ok({ picker: root._request !== 0 ? "active" : "idle" },
          { kind: "record" })
      }
    })
  }

  Component.onDestruction: IpcRouter.unregister("tools", root)

  Connections {
    target: AnnotationActions
    function onSettled(id, outcome) {
      if (id !== root._request) return
      const wasPublic = root._public
      if (wasPublic) root._finishOutcome(outcome)
      root._public = false
      root._request = 0
      if (wasPublic) AnnotationActions.close(id)
    }
  }

  // Hidden probe for a seeded freeze frame: decodes the PNG the caller
  // captured and reports its actual pixel size, mirroring the frame probe
  // the screenshots service uses for its own grabs. cache:false keeps one
  // full frame from being pinned for the rest of the session.
  Image {
    id: freezeProbe

    visible: false
    cache: false
    source: ""

    onStatusChanged: root._freezeProbeStatus()
  }

  // In-process region slot. A flow that needs the grab result opens through
  // here and reads the outcome through its own AnnotationActions connection;
  // `_public` marks the CLI gateway, whose answer is a rectangle.
  function requestRegion(spec) {
    if (root._request !== 0 || root._outcome !== null)
      return { ok: false, code: "busy", id: 0 }
    const opened = AnnotationActions.request("region", spec)
    if (!opened.ok) return opened
    root._public = false
    root._request = opened.id
    return opened
  }

  function regionSpec(id) { return AnnotationActions.spec(id) }
  function retargetRegion(id, screen) { return AnnotationActions.retarget(id, screen) }
  function closeRegion(id) {
    if (id === root._request) {
      root._request = 0
      root._public = false
    }
    return AnnotationActions.close(id)
  }

  function _resolveScreen(outputs) {
    const screens = Ui.validScreens || []
    if (outputs !== null && outputs !== undefined) {
      for (let i = 0; i < outputs.length; i++) {
        const name = String(outputs[i].name ?? "")
        for (let j = 0; j < screens.length; j++) {
          if (String(screens[j].name ?? "") === name) return screens[j]
        }
      }
    }
    return Ui.primaryScreen
  }

  // Value-bearing pick words arrive via ctx.words (the catalog tail is a
  // repeat string the router forwards verbatim). Canonical spellings are
  // `--freeze=<path>`, `--outputs=<json>` and `--mode=<value>`; the space
  // forms `--freeze <path>` etc. are accepted as aliases. A repeated value
  // word keeps its last spelling.
  function _parsePick(words) {
    const list = words || []
    const parsed = {
      ok: true, message: "", silent: false, logical: false,
      freeze: "", outputs: null, mode: "region"
    }
    let freezeSeen = false
    let outputsSeen = false
    let outputsText = ""
    const start = list.length >= 2 && String(list[0]) === "picker"
      && String(list[1]) === "pick" ? 2 : 0
    for (let i = start; i < list.length; i++) {
      const word = String(list[i])
      if (word === "silent") parsed.silent = true
      else if (word === "logical") parsed.logical = true
      else if (word === "--freeze" || word.startsWith("--freeze=")) {
        freezeSeen = true
        if (word === "--freeze") {
          if (i + 1 >= list.length) {
            parsed.ok = false; parsed.message = "--freeze needs a value"; return parsed
          }
          parsed.freeze = String(list[++i])
        } else parsed.freeze = word.slice("--freeze=".length)
      } else if (word === "--outputs" || word.startsWith("--outputs=")) {
        outputsSeen = true
        if (word === "--outputs") {
          if (i + 1 >= list.length) {
            parsed.ok = false; parsed.message = "--outputs needs a value"; return parsed
          }
          outputsText = String(list[++i])
        } else outputsText = word.slice("--outputs=".length)
      } else if (word === "--mode" || word.startsWith("--mode=")) {
        if (word === "--mode") {
          if (i + 1 >= list.length) {
            parsed.ok = false; parsed.message = "--mode needs a value"; return parsed
          }
          parsed.mode = String(list[++i])
        } else parsed.mode = word.slice("--mode=".length)
      } else {
        parsed.ok = false; parsed.message = "unknown pick option: " + word; return parsed
      }
    }
    if (parsed.mode !== "region" && parsed.mode !== "window" && parsed.mode !== "output") {
      parsed.ok = false; parsed.message = "unknown pick mode: " + parsed.mode; return parsed
    }
    if (freezeSeen && (parsed.freeze === "" || parsed.freeze.charAt(0) !== "/")) {
      parsed.ok = false; parsed.message = "the freeze path must be a non-empty absolute path"
      return parsed
    }
    if (outputsSeen) {
      let value = null
      try { value = JSON.parse(outputsText) } catch (e) {
        parsed.ok = false; parsed.message = "the outputs value is not valid JSON"; return parsed
      }
      if (!Array.isArray(value)) {
        parsed.ok = false; parsed.message = "the outputs value must be a JSON array"
        return parsed
      }
      for (let i = 0; i < value.length; i++) {
        const entry = value[i]
        if (entry === null || typeof entry !== "object" || Array.isArray(entry)
          || typeof entry.name !== "string" || entry.name === "") {
          parsed.ok = false
          parsed.message = "each output must be an object with a non-empty string name"
          return parsed
        }
      }
      parsed.outputs = value
    }
    return parsed
  }

  function _failFreeze(pending, reason) {
    if (root._freezePending !== pending) return
    root._freezePending = null
    freezeProbe.source = ""
    root._publicMode = "region"
    root._publicScreen = pending.screen
    root._publicFrameW = 0
    root._publicFrameH = 0
    root._finishOutcome({ code: "freeze_failed", reason: reason })
  }

  function _freezeProbeStatus() {
    const pending = root._freezePending
    if (pending === null) return
    if (String(freezeProbe.source) !== pending.url) return
    if (freezeProbe.status === Image.Loading) return
    if (freezeProbe.status === Image.Error) {
      root._failFreeze(pending, "the freeze image could not be read")
      return
    }
    if (freezeProbe.status !== Image.Ready) return
    const fw = Math.round(freezeProbe.implicitWidth)
    const fh = Math.round(freezeProbe.implicitHeight)
    if (!(fw > 0 && fh > 0)) {
      root._failFreeze(pending, "the freeze image could not be read")
      return
    }
    root._freezePending = null
    freezeProbe.source = ""
    const opened = root.requestRegion({
      screen: pending.screen, url: pending.url, frameW: fw, frameH: fh,
      immediate: false, silent: pending.silent === true, jobId: 0, flowId: 0
    })
    root._publicMode = "region"
    root._publicScreen = pending.screen
    root._publicFrameW = fw
    root._publicFrameH = fh
    if (!opened.ok) {
      root._finishOutcome({ code: "freeze_failed",
        reason: "the region picker is not available" })
      return
    }
    root._public = true
  }

  function _registerPending(ctx, parsed) {
    if (!ctx || typeof ctx.pending !== "function") return null
    const token = ctx.pending(function () { root._stop() })
    root._pending.push({ token: token, ctx: ctx, logical: parsed.logical === true,
      socket: ctx.hasSink === true })
    return token
  }

  function _outcomeFrame(outcome, logical, mode, screen, storedFrameW, storedFrameH) {
    const code = String(outcome.code)
    if (mode === "window") {
      if (code !== "chosen")
        return Protocol.error("cancelled", "the selection was discarded")
      const wx = Number(outcome.x) || 0
      const wy = Number(outcome.y) || 0
      if (logical) {
        if (screen === null)
          return Protocol.error("unavailable", "the selected screen is no longer available")
        return Protocol.ok({
          x: (Number(screen.x) || 0) + wx, y: (Number(screen.y) || 0) + wy,
          w: Number(outcome.w) || 0, h: Number(outcome.h) || 0,
          address: String(outcome.address ?? "")
        }, { kind: "record" })
      }
      return Protocol.ok({
        x: wx, y: wy,
        w: Number(outcome.w) || 0, h: Number(outcome.h) || 0,
        address: String(outcome.address ?? "")
      }, { kind: "record" })
    }
    if (code === "freeze_failed")
      return Protocol.error("unavailable", String(outcome.reason ?? "the freeze image could not be read"))
    if (code !== "accepted")
      return Protocol.error("cancelled", "the selection was discarded")
    const x = Number(outcome.x) || 0
    const y = Number(outcome.y) || 0
    const w = Number(outcome.w) || 0
    const h = Number(outcome.h) || 0
    if (logical) {
      if (screen === null)
        return Protocol.error("unavailable", "the selected screen is no longer available")
      // The crop rectangle is in frame pixels: the live grab's frame, or
      // the seeded freeze frame when this pick was seeded. Round both
      // edges on the desktop grid.
      const frameW = Number(outcome.grabFrameW) > 0 ? Number(outcome.grabFrameW) : storedFrameW
      const frameH = Number(outcome.grabFrameH) > 0 ? Number(outcome.grabFrameH) : storedFrameH
      const sx = frameW > 0 ? screen.width / frameW : 1
      const sy = frameH > 0 ? screen.height / frameH : 1
      const left = Math.round(x * sx)
      const top = Math.round(y * sy)
      return Protocol.ok({
        x: screen.x + left, y: screen.y + top,
        w: Math.max(1, Math.round((x + w) * sx) - left),
        h: Math.max(1, Math.round((y + h) * sy) - top)
      }, { kind: "record" })
    }
    return Protocol.ok({ x: x, y: y, w: w, h: h }, { kind: "record" })
  }

  function _finishOutcome(outcome) {
    const list = root._pending.slice()
    root._pending = []
    if (list.length === 0) {
      root._outcome = outcome
      return
    }
    let pollOutcome = null
    for (let i = 0; i < list.length; i++) {
      const entry = list[i]
      const frame = root._outcomeFrame(outcome, entry.logical, root._publicMode,
        root._publicScreen, root._publicFrameW, root._publicFrameH)
      entry.ctx.settle(entry.token, frame)
      if (!entry.socket) pollOutcome = outcome
    }
    // The synchronous IpcHandler path has no push channel: keep the old
    // polling contract by retaining the outcome for the next pick call.
    root._outcome = pollOutcome
  }

  function _cancelPending() {
    const list = root._pending.slice()
    root._pending = []
    for (let i = 0; i < list.length; i++) {
      const entry = list[i]
      entry.ctx.settle(entry.token, Protocol.error("cancelled", "the selection was discarded"))
    }
  }

  function _pick(words, ctx) {
    const parsed = root._parsePick(words)
    if (!parsed.ok)
      return Protocol.error("invalid-argument", parsed.message)
    if (root._outcome !== null) {
      const outcome = root._outcome
      root._outcome = null
      const screen = root._publicScreen
      root._publicScreen = null
      const mode = root._publicMode || "region"
      const storedFrameW = root._publicFrameW
      const storedFrameH = root._publicFrameH
      root._publicMode = "region"
      root._publicFrameW = 0
      root._publicFrameH = 0
      return root._outcomeFrame(outcome, parsed.logical, mode, screen, storedFrameW, storedFrameH)
    }
    if (root._request !== 0 || root._freezePending !== null) {
      root._registerPending(ctx, parsed)
      return Protocol.ok({ pending: true }, { kind: "record" })
    }
    const screen = root._resolveScreen(parsed.outputs)
    if (parsed.mode === "output") {
      if (screen === null || String(screen.name ?? "") === "")
        return Protocol.error("unavailable", "the selected screen is no longer available")
      return Protocol.ok({ name: String(screen.name) }, { kind: "record" })
    }
    if (screen === null)
      return Protocol.error("unavailable", parsed.mode === "window"
        ? "the window picker is not available" : "the region picker is not available")
    if (parsed.mode === "window") {
      const openedWindow = AnnotationActions.request("window", { screen: screen })
      if (!openedWindow.ok)
        return Protocol.error(openedWindow.code === "busy" ? "busy" : "unavailable",
          "the window picker is not available")
      root._public = true
      root._publicScreen = screen
      root._publicMode = "window"
      root._publicFrameW = 0
      root._publicFrameH = 0
      root._registerPending(ctx, parsed)
      return Protocol.ok({ pending: true }, { kind: "record" })
    }
    if (parsed.freeze !== "") {
      const url = Paths.toFileUrl(parsed.freeze)
      root._freezeSeq++
      root._freezePending = {
        seq: root._freezeSeq, url: url, screen: screen,
        silent: parsed.silent === true
      }
      root._publicMode = "region"
      root._publicScreen = screen
      root._publicFrameW = 0
      root._publicFrameH = 0
      freezeProbe.source = url
      root._registerPending(ctx, parsed)
      return Protocol.ok({ pending: true }, { kind: "record" })
    }
    const opened = root.requestRegion({
      screen: screen,
      url: "", frameW: 0, frameH: 0, immediate: true,
      silent: parsed.silent === true, jobId: 0, flowId: 0
    })
    if (!opened.ok)
      return Protocol.error(opened.code === "busy" ? "busy" : "unavailable",
        "the region picker is not available")
    root._public = true
    root._publicScreen = screen
    root._publicMode = "region"
    root._publicFrameW = 0
    root._publicFrameH = 0
    root._registerPending(ctx, parsed)
    return Protocol.ok({ pending: true }, { kind: "record" })
  }

  function _stop() {
    root._cancelPending()
    if (root._request !== 0) {
      const id = root._request
      // A flow consumer learns the dismissal through the same settled signal
      // it uses for an Escape, so it can release its claim and its overlay.
      if (!root._public) AnnotationActions.settle(id, { code: "cancelled" })
      root.closeRegion(id)
    }
    root._freezeSeq++
    root._freezePending = null
    freezeProbe.source = ""
    root._outcome = null
    root._publicScreen = null
    root._publicMode = "region"
    root._publicFrameW = 0
    root._publicFrameH = 0
    return Protocol.ok(undefined)
  }
}
