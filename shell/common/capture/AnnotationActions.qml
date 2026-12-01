pragma Singleton

import Quickshell
import "../runtime/HandlerSlot.js" as HandlerSlot

// Neutral request/result contract between the headless capture service and
// the on-demand annotation controller. The service never names an
// annotation type: it asks for a view with a typed request, gets a typed
// request id back, and learns the outcome through one signal. The
// controller adopts one stable handler and owns every view object it
// builds, so presentation stays in the feature and capture state stays in
// the service.
//
//   AnnotationActions.adopt(handler)                   // annotation controller
//   const res = AnnotationActions.request("region", spec)      // service
//   AnnotationActions.settle(res.id, outcome)          // annotation controller
//   AnnotationActions.close(res.id)                    // service teardown
//
// The adopted handler takes one typed command record and answers
// true, "busy" or a refusal for an open; the other three commands carry
// the request id and are resolved from the same slots the open filled, so
// a command can never name a view the controller does not hold.
//
// Ids only move forward and a settled outcome fires synchronously inside
// settle(), so a capture flow continues on the same tick it asked for the
// view and an answer for a superseded id is refused instead of
// overwriting a newer one. Every entry point answers a defined value: an
// absent controller is "no_controller", never a silent no-op.
//
// A request record is a frozen, per-kind whitelist and an outcome record is
// a frozen, per-kind code vocabulary, so neither side can smuggle an
// untyped field across the boundary. One exception is deliberate: a region
// acceptance carries the grab result the capture pipeline still has to
// save. That value is an in-process handle, lives only until the service
// releases the id, and is never serialized.
Singleton {
  id: root

  // The one cross-boundary signal. A view that is already gone, an id the
  // service has stopped tracking, or a code the kind does not define is
  // refused, so only a real, matched outcome ever reaches a consumer.
  signal settled(int id, var outcome)

  // Emitted the first time the last live request is released, so the demand
  // side can let the controller go instead of holding a demand-loaded unit
  // for the rest of the session. It is a demand-side hint, not a teardown:
  // a request that arrives during the grace period keeps the controller.
  signal drained()

  readonly property var kinds: Object.freeze(["picker", "region", "editor", "window"])

  // The layer-shell namespace the picker maps with. The capture service
  // waits for the compositor to report this surface unmapped before a
  // frame is grabbed, so the name is contract vocabulary rather than a
  // detail either side may spell for itself.
  readonly property string pickerLayerNamespace: "vibranium:capture-picker"

  // The native window selector's namespace, with the same contract: the
  // capture service waits for this surface to be reported unmapped before it
  // grabs the frame the chosen window is cut from.
  readonly property string windowLayerNamespace: "vibranium:capture-window"

  // One controller answers requests. A second handler is refused so two
  // controllers cannot both claim a request, and identity comparison is
  // what keeps a re-adopt of the same controller idempotent.
  property var _handler: null
  property int _generation: 0
  // id -> frozen request record. A plain object, not a reactive property:
  // nothing binds to the map, every read goes through spec().
  property var _requests: Object.create(null)
  // The demand hook. The composition root binds a function that builds the
  // controller; common never names an annotation type, so this is a
  // callback, not an import. A service that asks for a view while no
  // controller exists asks the hook first and retries once.
  property var _ensure: null
  // The last terminal answer from the hook, or null. A throw, "pending" and a
  // missing answer are not terminal: the next demand asks the hook again. Only
  // a denial stops a hook that really failed from being reconstructed on every
  // demand, and only a readiness edge or a new hook clears it.
  property var _ensureDenial: null
  // Why the most recent demand could not get a controller. Shared with the
  // caller on the refusal so it can tell a terminal failure from a unit that
  // is simply not ready yet.
  property string _ensureReason: ""

  function hasController() {
    return root._handler !== null
  }

  function liveRequests() {
    return Object.keys(root._requests).length
  }

  // Bound by the composition root only. Rebinding the same function is a
  // no-op, so a reload that re-runs the binding cannot orphan a controller
  // that already adopted.
  function bind(ensureFn) {
    if (typeof ensureFn !== "function") return false
    if (root._ensure === ensureFn) return true
    root._ensure = ensureFn
    root._retireDenial()
    return true
  }

  // A controller arriving is the observable readiness edge: either the unit
  // the hook demand-loaded reached its controller, or another source adopted
  // one. A denial recorded before that edge says nothing about the unit that
  // exists now, so let the next demand ask the hook again.
  function _retireDenial() {
    root._ensureDenial = null
    root._ensureReason = ""
  }

  // The demand side's answer: build the controller, or say why not. The hook
  // may return true (built), false (a construction that failed, terminal) or
  // "pending" (the unit is not ready yet, so the next demand asks again).
  // A throw and a missing answer are "not ready" too: a capture keypress
  // during startup must not kill the flow for the whole session. Only false
  // latches a denial, and the reason travels with the refusal so a caller can
  // decide whether to retry on a later readiness edge.
  function ensureController() {
    if (root._handler !== null) {
      root._retireDenial()
      return true
    }
    if (root._ensure === null) {
      root._ensureReason = "no_hook"
      return false
    }
    if (root._ensureDenial !== null) {
      root._ensureReason = root._ensureDenial.reason
      return false
    }
    let answered
    try {
      answered = root._ensure()
    } catch (ignored) {
      // A transient throw while the unit starts up is not a verdict.
      root._ensureReason = "threw"
      return false
    }
    if (root._handler !== null) {
      root._retireDenial()
      return true
    }
    if (answered === "pending") {
      root._ensureReason = "pending"
      return false
    }
    if (answered === undefined || answered === null) {
      // The hook did not report. Treat it like "pending" instead of latching a
      // silently broken hook forever.
      root._ensureReason = "no_answer"
      return false
    }
    root._ensureDenial = Object.freeze({ reason: "failed" })
    root._ensureReason = "failed"
    return false
  }

  function adopt(handler) {
    if (!HandlerSlot.canAdopt(root._handler, handler)) return false
    root._handler = handler
    root._retireDenial()
    return true
  }

  function release(handler) {
    if (!HandlerSlot.canRelease(root._handler, handler)) return false
    root._handler = null
    return true
  }

  // The typed request entry point. The id is minted and published BEFORE the
  // controller is called, and the record is installed before it too. Both
  // matter: a view that settles synchronously out of its own construction
  // has to be able to find the record and the id it is settling, or the
  // outcome is dropped and the service waits forever for an answer that
  // cannot arrive.
  //
  // A request the controller refused gives its record back but keeps the id
  // spent. An id is never reused, because a late outcome for a refused open
  // would then attach to whatever request reuses the number.
  function request(kind, raw) {
    const normalized = root._spec(kind, raw)
    if (normalized === null) return { ok: false, code: "invalid", id: 0 }
    if (root._handler === null && !root.ensureController()) {
      return {
        ok: false, code: "no_controller",
        reason: root._ensureReason || "not_ready", id: 0
      }
    }
    const id = root._generation + 1
    root._generation = id
    root._requests[id] = normalized
    const answer = root._command({ code: "open", id: id, request: normalized })
    if (answer === true) return { ok: true, code: "opened", id: id }
    // The controller did not take the view, so nothing is tracking it.
    delete root._requests[id]
    if (answer === "busy") return { ok: false, code: "busy", id: 0 }
    return { ok: false, code: "refused", id: 0 }
  }

  // The request a live id was created from, or null. This is the identity
  // the capture flow validates against instead of reading fields off a
  // view object it does not own.
  function spec(id) {
    const key = root._key(id)
    if (key === null) return null
    const record = root._requests[key]
    return record === undefined ? null : record
  }

  // The controller's answer. Normalized against the id's kind before the
  // signal fires, so a consumer can switch on a closed vocabulary instead
  // of probing optional fields.
  function settle(id, raw) {
    const key = root._key(id)
    if (key === null) return false
    const record = root._requests[key]
    if (record === undefined) return false
    const outcome = root._outcome(record.kind, raw)
    if (outcome === null) return false
    root.settled(key, outcome)
    return true
  }

  // Output reconciliation: the screen object for a live id is replaced, and
  // the stored record follows so a later spec() read sees the current one.
  function retarget(id, screen) {
    const key = root._key(id)
    if (key === null) return false
    const record = root._requests[key]
    if (record === undefined || screen === null || screen === undefined) return false
    const next = Object.freeze(Object.assign({}, record, { screen: screen }))
    root._requests[key] = next
    root._command({ code: "retarget", id: key, screen: screen })
    return true
  }

  // The service is done with the view: it goes now. Idempotent, so a
  // teardown that races a settled outcome is a no-op rather than a double
  // destroy.
  function close(id) {
    return root._release(id, "close")
  }

  // The view is closing itself (it already answered), so only the tracking
  // is dropped - the controller keeps the object until it is gone.
  function abandon(id) {
    return root._release(id, "abandon")
  }

  function _release(id, code) {
    const key = root._key(id)
    if (key === null) return false
    const record = root._requests[key]
    if (record === undefined) return false
    delete root._requests[key]
    root._command({ code: code, id: key, kind: record.kind })
    // The last release is what lets a demand-loaded controller go. It is
    // only ever a hint: the demand side re-reads liveRequests() when its
    // grace period expires, so a request that opened in between keeps the
    // controller alive.
    if (root.liveRequests() === 0) root.drained()
    return true
  }

  function _command(command) {
    if (root._handler === null) return null
    const frozen = Object.freeze(command)
    try {
      return root._handler(frozen)
    } catch (ignored) {
      return null
    }
  }

  // --- typed records ---
  function _spec(kind, raw) {
    if (root.kinds.indexOf(String(kind)) < 0) return null
    if (raw === null || typeof raw !== "object" || Array.isArray(raw)) return null
    if (raw.screen === null || raw.screen === undefined) return null
    const fields = root._fields(String(kind))
    const record = { kind: String(kind), screen: raw.screen }
    for (let i = 0; i < fields.length; i++) {
      const field = fields[i]
      if (Object.prototype.hasOwnProperty.call(record, field)) continue
      const value = raw[field]
      record[field] = value === undefined ? null : value
    }
    return Object.freeze(record)
  }

  function _outcome(kind, raw) {
    if (raw === null || typeof raw !== "object" || Array.isArray(raw)) return null
    const codes = root._codes(String(kind))
    const code = String(raw.code)
    if (codes.indexOf(code) < 0) return null
    const fields = root._outcomes(String(kind))[code]
    const record = { code: code }
    for (let i = 0; i < fields.length; i++) {
      const field = fields[i]
      const value = raw[field]
      record[field] = value === undefined ? null : value
    }
    return Object.freeze(record)
  }

  function _fields(kind) {
    if (kind === "picker") return []
    if (kind === "window") return []
    if (kind === "region") {
      return ["url", "frameW", "frameH", "immediate", "jobId", "flowId", "silent"]
    }
    return ["shotPath", "savePath", "saveToDisk", "fileType", "runtimeDir",
      "directSource", "flowId", "showNotification"]
  }

  function _codes(kind) {
    if (kind === "picker") return ["chosen", "windowShot", "regionShot", "failed", "cancelled", "closed"]
    if (kind === "window") return ["chosen", "cancelled", "closed"]
    if (kind === "region") return ["accepted", "cancelled", "failed"]
    return ["closed"]
  }

  function _outcomes(kind) {
    if (kind === "picker") {
      return {
        chosen: ["mode"], cancelled: [], closed: [],
        // The address identifies the toplevel. Geometry is output-local.
        windowShot: ["x", "y", "w", "h", "address"],
        regionShot: ["x", "y", "w", "h", "grab", "grabFrameW", "grabFrameH"],
        failed: ["reason"]
      }
    }
    if (kind === "window") {
      // Geometry is output-local. The toplevel address crosses by value.
      return { chosen: ["x", "y", "w", "h", "address"], cancelled: [], closed: [] }
    }
    if (kind === "region") {
      // grab/grabFrameW/grabFrameH carry the accepted frame the capture
      // pipeline still has to save; they are in-process handles, dropped
      // with the request record.
      return {
        accepted: ["x", "y", "w", "h", "grab", "grabFrameW", "grabFrameH"],
        cancelled: [],
        failed: ["reason"]
      }
    }
    return { closed: [] }
  }

  function _key(id) {
    const key = Number(id)
    if (!isFinite(key) || key <= 0 || Math.floor(key) !== key) return null
    if (key > root._generation) return null
    return key
  }
}
