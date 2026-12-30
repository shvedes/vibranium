pragma ComponentBehavior: Bound

// procComponent.createObject is typed QObject by qmllint; the Component's
// actual object is a Process (see shell/common/Exec.qml for the same reason).
// qmllint disable missing-property
import QtQml
import QtQuick
import Quickshell.Io
import qs.common

import Vibranium.Common.Core 1.0
import Vibranium.Common.Menu 1.0

// Shared row actions for the Menu singleton.
//
// Every mutation a row can cause lives here. The UI delegates and the public
// gateway both call these methods through Menu with the same normalized row
// and a context naming the page, the view and the caller. The context may
// carry two delegate-only callbacks (`collapse` and `focus`) for visual
// mechanics; a gateway call supplies neither and never inspects `currentItem`.
//
// One state owner: all held state (bundle, stack, runtime store, revision,
// refs, claims) belongs to `service` (Menu). This component holds no parallel
// state; only the Process factory needed to launch command templates.
Item {
  id: root
  required property var service

  // --- shared row actions ---------------------------------------------------
  // Every mutation a row can cause lives here. The UI delegates and the public
  // gateway both call these methods with the same normalized row and a context
  // naming the page, the view and the caller. The context may carry two
  // delegate-only callbacks (`collapse` and `focus`) for visual mechanics; a
  // gateway call supplies neither and never inspects `currentItem`.

  function rowCanOperate(item, ancestors) {
    if (!item) return false
    if (MenuIpc.layoutRow(item.type)) return false
    const chain = (ancestors || []).concat([item])
    for (let i = 0; i < chain.length; i++) {
      const row = chain[i]
      if (!row || row.enabled === false || service.isDisabled(row) || service.isUnavailable(row)) return false
    }
    return true
  }

  function rowState(item) { return service.stateOf(item) }

  function _actionWasFiltered() { return service.scopedActive }

  function _clearActionFilter(item) {
    if (!service.scopedActive) return
    if (item && item.scopedResult === true) return
    if (service.panel) service.panel._scopedClearByAction = true
    service.clearScoped()
  }

  function _collapseRow(item, ctx) {
    if (ctx && typeof ctx.collapse === "function") ctx.collapse()
    else {
      service.clearDescendantState(item)
      service.setExpanded(item, false)
      const st = service.stateOf(item)
      if (st.promptOpen || st.confirmKind !== "") service._setRowState(item, {
        promptOpen: false, confirmKind: "", confirmStage: 0
      })
      if (MenuLib.isFlow(item)) service.resetFlow(item)
    }
  }

  function _focusEditor(ctx) {
    if (ctx && typeof ctx.focus === "function") ctx.focus()
  }

  // Copy-on-write patch of a row's shared modal state.
  function _setRowState(item, patch) {
    if (!item || !item.uid) return
    const st = service._rawState(item)
    for (const key in patch) st[key] = patch[key]
    service.rev++
  }

  function setPromptOpen(item, value) {
    if (!item) return
    service._setRowState(item, { promptOpen: value === true })
  }

  function confirmKindOf(item) {
    const st = service.stateOf(item)
    return String(st.confirmKind || "")
  }

  function confirmStageOf(item) {
    return Number(service.stateOf(item).confirmStage) || 0
  }

  function rowSetExpanded(item, value, ctx) {
    if (!item) return false
    if (MenuLib.isFlow(item) && value === false) service.resetFlow(item)
    service.setExpanded(item, value === true)
    return true
  }

  // A toggle flips through the same precedence the delegate used: provider
  // first, then guarded mirror, then the owning settings store.
  function rowSetToggle(item, state, ctx) {
    if (!item || !service.rowCanOperate(item, ctx && ctx.ancestors)) return false
    const _wasFiltered = service._actionWasFiltered()
    try {
      if (service.handleToggle(item, state)) return true
      const guarded = typeof item.checked === "string" && item.checked !== ""
      if (guarded) {
        service.setGuardChecked(item, state)
        if (item.onToggle) service.runCommand(item.onToggle, state)
        service.refreshGuards()
      } else {
        if (item.var === "" && !item.onToggle) return false
        if (!service.setChecked(item, state)) return false
        if (item.onToggle) service.runCommand(item.onToggle, state)
      }
      return true
    } finally {
      if (_wasFiltered) service._clearActionFilter(item)
    }
  }

  // Grid and list action dispatch. The grid route keeps its existing order:
  // dynamic `insert` and the command first, then the close; a list route
  // closes before dispatch unless `keepOpen`.
  function rowRunAction(item, ctx) {
    if (!item || !service.rowCanOperate(item, ctx && ctx.ancestors)) return false
    if (item.id === "timer.stop") {
      service.handleConfirm({ id: "timer" })
      return true
    }
    const view = ctx && ctx.view === "grid" ? "grid" : "list"
    if (view === "grid") {
      const pageId = ctx && ctx.pageId ? ctx.pageId : service.pageId
      const api = service.dynamicApi(pageId)
      if (api && typeof api.insert === "function") api.insert(String(item.value ?? ""))
      let cmd = String(item.command ?? "")
      if (cmd === "") {
        const pg = service.pageById(pageId)
        if (pg && typeof pg.command === "string") cmd = pg.command
      }
      if (item.call !== "") service.runCall(item.call, item.value !== undefined ? item.value : "")
      else if (cmd !== "") service.runCommand(cmd, item.value !== undefined ? item.value : "")
      if (item.keepOpen !== true) service.close()
      return true
    }
    if (item.keepOpen !== true) service.close()
    if (item.call !== "") service.runCall(item.call, item.value !== undefined ? item.value : "")
    else service.runCommand(item.command, item.value !== undefined ? item.value : "")
    return true
  }

  function rowOpen(item, ctx) {
    if (!item) return false
    if (item.type === "submenu") {
      const panel = service.panel || service.probeSource
      if (panel && typeof panel.pushPage === "function") panel.pushPage(item.page)
      else service.push(item.page)
      return true
    }
    if (item.type === "select" || item.type === "group" || item.type === "expandable") {
      if (item.infoOnly && (item.type === "expandable")) return false
      service.setExpanded(item, true)
      return true
    }
    if (item.type === "number" || item.type === "range" || item.type === "text") {
      // Seeding the editor is not a persisted write: it makes the field show
      // the value the commit will use. Write the row's state directly -
      // setValue would persist a var-bound row, queueing a daemon write on
      // every open, whose revision bump makes neighbour Hypr rows fall back
      // from observed to desired until the next observation lands.
      if (!service.isExpanded(item)) {
        service._rawState(item).value = item.type === "text"
          ? String(service.valueOf(item) ?? "")
          : (ctx && ctx.numeric !== undefined ? Number(ctx.numeric) : service._numericFor(item))
      }
      service.setExpanded(item, true)
      _focusEditor(ctx)
      return true
    }
    return false
  }

  function _numericFor(item) {
    if (!item) return 0
    const v = service.valueOf(item)
    return MenuAction.numericSeed(item, v)
  }

  function rowClose(item, ctx) {
    if (!item) return false
    service._collapseRow(item, ctx)
    return true
  }

  function rowSetInfo(item, value, ctx) {
    if (!item) return false
    service.setInfo(item, value === true)
    return true
  }

  function rowChoose(item, value, ctx) {
    if (!item) return false
    if (item.type === "option") {
      const parent = service.itemByUid(item._parentUid)
      if (parent && !service.rowCanOperate(parent, ctx && ctx.ancestors)) return false
      return service.commitOption(item)
    }
    if (!service.rowCanOperate(item, ctx && ctx.ancestors)) return false
    const _wasFiltered = service._actionWasFiltered()
    try {
      if (MenuLib.isFlow(item) && String(item.type) === "select") {
        if (service.rowFlowAdvance(value, ctx)) return true
        service.rowFlowCommit(ctx)
        return true
      }
      if (item.editValue !== undefined && String(value) === String(item.editValue)) {
        service.setPromptOpen(item, true)
        service.setExpanded(item, true)
        _focusEditor(ctx)
        return true
      }
      const isAction = item.var === "" && (item.onSelect !== "" || item.onCall !== "")
      service._collapseRow(item, ctx)
      const st = service.stateOf(item)
      if (!isAction && String(st.value) === String(value)) return true
      if (!service.setValue(item, value)) return false
      if (isAction) {
        if (item.keepOpen === true) {
          if (item.onCall !== "") service.runCall(item.onCall, value)
          else service.runCommand(item.onSelect, value)
        } else {
          service.close()
          Qt.callLater(() => item.onCall !== ""
            ? service.runCall(item.onCall, value)
            : service.runCommand(item.onSelect, value))
        }
      } else {
        if (item.onCall !== "") service.runCall(item.onCall, value)
        else service.runCommand(item.onSelect, value)
      }
      return true
    } finally {
      if (_wasFiltered) service._clearActionFilter(item)
    }
  }

  // Commit the value an editor holds. Text is trimmed, numbers are parsed as
  // a leading decimal then clamped and quantized, and the display-unit rule
  // is the same one Entry used for onChange.
  function rowCommitEdit(item, text, ctx) {
    if (!item) return false
    if (MenuLib.isFlow(item)) {
      if (service.rowFlowAdvance(text, ctx)) return true
      service.rowFlowCommit(ctx)
      return true
    }
    if (service.confirmKindOf(item) !== "") return false
    if (service.stateOf(item).promptOpen) {
      const typed = String(text).trim()
      service.setPromptOpen(item, false)
      service._collapseRow(item, ctx)
      if (typed !== "" && item.editCall !== undefined && item.editCall !== "")
        service.runCall(item.editCall, typed)
      return true
    }
    if (item.type === "text") {
      const t = String(text).trim()
      if (item.var !== undefined && item.var !== "") {
        if (!service.setValue(item, t)) return false
        if (t !== "" && item.onSubmit) service.runCommand(item.onSubmit, t)
        service._collapseRow(item, ctx)
        return true
      }
      if (item.allowEmpty !== true && t === "" && item.onSubmit) {
        service._collapseRow(item, ctx)
        return true
      }
      if (item.onSubmit) {
        // A caller-supplied shell template may only be interpolated with a
        // quoted, standalone %v token. The UI path keeps its configured
        // template unchanged and passes the text as the raw substitution
        // value, exactly as the editor always did. Validate before the write.
        const template = ctx && ctx.origin === "ui" ? item.onSubmit
          : MenuIpc.safeShellTemplate(item.onSubmit) ? item.onSubmit : null
        if (template === null) return false
        // The UI keeps its clear-then-run rule. A gateway write reports the
        // value it committed, so the typed text stays in the row's value slot.
        if (ctx && ctx.origin === "ui") service.setValue(item, "")
        else service.setValue(item, t)
        if (ctx && ctx.origin === "ui") service.runCommand(template, t)
        else service.runCommand(MenuIpc.quoteShellValue(template, t), "")
      } else service.setValue(item, t)
      service._collapseRow(item, ctx)
      return true
    }
    if (item.type === "number" || item.type === "range") {
      const raw = String(text).trim()
      if (raw === "") { service._collapseRow(item, ctx); return true }
      const next = MenuAction.commitNumeric(raw, Number(item.min) || 0, Number(item.max) || 0)
      if (next === null) return false
      if (!service.setValue(item, next)) return false
      if (!service.handleNumberChange(item, next) && item.onChange !== "")
        service.runCommand(item.onChange, Format.fixed(next, MenuLib.decimalsOf(Number(item.step) || 1))
          + MenuLib.unitSuffix(item.unit))
      service._collapseRow(item, ctx)
      if (item.close === true) service.close()
      return true
    }
    return false
  }

  function rowStep(item, direction, ctx) {
    if (!item || (item.type !== "number" && item.type !== "range")) return false
    if (!service.rowCanOperate(item, ctx && ctx.ancestors)) return false
    if (service.isNumberActive(item)) return false
    const ctx2 = ctx || {}
    const stepSize = ctx2.numeric !== undefined ? Number(ctx2.step !== undefined ? ctx2.step : item.step) : (Number(item.step) || 1)
    const lo = ctx2.minimum !== undefined ? Number(ctx2.minimum) : Number(item.min) || 0
    const hi = ctx2.maximum !== undefined ? Number(ctx2.maximum) : Number(item.max) || 0
    const current = ctx2.numeric !== undefined ? Number(ctx2.numeric) : Number(service._numericFor(item))
    const next = MenuAction.stepValue(current, direction, stepSize || 1, lo, hi)
    if (next === current) return true
    if (!service.setValue(item, next)) return false
    if (!service.handleNumberChange(item, next) && item.onChange !== "")
      service.runCommand(item.onChange, Format.fixed(next,
        ctx2.decimals !== undefined ? Number(ctx2.decimals) : MenuLib.decimalsOf(stepSize))
        + (ctx2.unit !== undefined ? String(ctx2.unit) : MenuLib.unitSuffix(item.unit)))
    return true
  }

  // --- staged flow (one cursor per flow uid) --------------------------------

  function _flowDraft(item, value, hasValue) {
    const uid = item ? item.uid : ""
    if (!uid) return false
    const st = service._flowState(item)
    st.draft = { set: hasValue === true, value: value }
    service.rev++
    return true
  }

  function rowFlowAdvance(value, ctx) {
    const item = ctx && ctx.item ? ctx.item : null
    const src = item && MenuLib.isFlow(item) ? item : null
    if (!src || !service.isExpanded(src)) return false
    const idx = service.flowIndexOf(src)
    const stage = MenuLib.flowStep(src, idx)
    if (!stage) return false
    if (stage.required && String(value === undefined || value === null ? "" : value).trim() === "") return false
    if (stage.kind === "select" || stage.kind === "number" || stage.kind === "range"
      || stage.kind === "text") {
      service._flowDraft(src, value, true)
    }
    const st = service._flowState(src)
    // The answer belongs to the stage that was just committed, not to the
    // next one. Storing it before stepping also lets skipUnless see it: a
    // later stage gated on "enter" cannot be judged from a value map that
    // still omits the choice that was just made.
    if (value !== undefined) st.values[String(idx)] = value
    const values = service.flowValuesOf(src)
    const next = MenuLib.nextFlowIndex(src, idx + 1, values)
    if (next >= MenuLib.flowCount(src)) {
      // The last stage was answered: arm the one-shot commit. Another commit
      // is then refused until the flow is reopened.
      st.draft = { set: false, value: null }
      st.ready = true
      service.rev++
      return false
    }
    if (Array.isArray(st.visited) && st.visited.indexOf(next) < 0) st.visited.push(next)
    st.index = next
    st.draft = { set: false, value: null }
    service.rev++
    _focusEditor(ctx)
    return true
  }

  function rowFlowSet(step, value, ctx) {
    const item = ctx && ctx.item ? ctx.item : null
    const src = item && MenuLib.isFlow(item) ? item : null
    if (!src) return false
    const idx = Number(step) || 0
    if (idx !== service.flowIndexOf(src)) return false
    const stage = MenuLib.flowStep(src, idx)
    if (!stage) return false
    if (stage.sensitive === true) return false
    return service._flowDraft(src, value, true)
  }

  function rowFlowBack(ctx) {
    const item = ctx && ctx.item ? ctx.item : null
    const src = item && MenuLib.isFlow(item) ? item : null
    if (!src || service.flowIndexOf(src) <= 0) return false
    const st = service._flowState(src)
    // A revisited step clears everything after it.
    const back = MenuAction.flowBacktrack(st, service.flowIndexOf(src))
    st.values = back.values
    st.visited = back.visited
    st.index = back.index
    st.ready = false
    st.draft = { set: false, value: null }
    if (!service.isExpanded(src)) service.setExpanded(src, true)
    service.rev++
    _focusEditor(ctx)
    return true
  }

  function rowFlowCommit(ctx) {
    const item = ctx && ctx.item ? ctx.item : null
    const src = item && MenuLib.isFlow(item) ? item : null
    if (!src) return false
    const st = service._flowState(src)
    if (st.ready !== true) return false
    for (let i = 0; i < (st.visited || []).length; i++) {
      const step = MenuLib.flowStep(src, Number(st.visited[i]))
      if (step && step.required && String(st.values[String(st.visited[i])] ?? "").trim() === "")
        return false
    }
    const vals = Object.assign({}, st.values)
    const draft = st.draft
    if (draft && draft.set === true) vals[String(service.flowIndexOf(src))] = draft.value
    st.draft = { set: false, value: null }
    service.rev++
    const last = Array.isArray(st.visited) && st.visited.length > 0
      ? st.visited[st.visited.length - 1] : MenuLib.flowCount(src) - 1
    const text = vals[String(last)] !== undefined ? String(vals[String(last)]) : ""
    const handled = service.handleFlow(src, vals)
    service._collapseRow(src, ctx)
    if (handled) return true
    const shell = function (template) {
      if (ctx && ctx.origin === "ipc" && MenuIpc.safeShellTemplate(template))
        service.runCommand(MenuIpc.quoteShellValue(template, text), "")
      else service.runCommand(template, text)
    }
    if (item.onCall !== "") service.runCall(item.onCall, text)
    else if (item.onSelect !== "") shell(item.onSelect)
    else if (item.onChange !== "") shell(item.onChange)
    else if (item.editCall !== "") service.runCall(item.editCall, text)
    else if (item.onSubmit !== "") shell(item.onSubmit)
    if (item.close === true) service.close()
    return true
  }

  function rowFlowCancel(ctx) {
    const item = ctx && ctx.item ? ctx.item : null
    if (!item) return false
    service.resetFlow(item)
    service._collapseRow(item, ctx)
    return true
  }

  // --- shared confirmation and deletion ------------------------------------

  function rowConfirm(item, kind, ctx) {
    if (!item) return false
    const descriptor = kind === "delete"
      ? (service._deleteConfirmFor ? service._deleteConfirmFor(item) : null)
      : service.confirmFor(item)
    if (!descriptor) return false
    if (kind === "activate" && descriptor.action === "clearHistory"
      && Registry.get("appLauncher", "hasUsageHistory") === false) return false
    const st = service.stateOf(item)
    const activeKind = String(st.confirmKind || "")
    const stages = Number(descriptor.stages) || 1
    let stage = Number(st.confirmStage) || 0
    if (activeKind !== kind) { stage = 1; service._setRowState(item, { confirmKind: kind, confirmStage: 1 }) }
    else if (stage === 0) { stage = 1; service._setRowState(item, { confirmStage: 1 }) }
    else if (stage < stages) { stage++; service._setRowState(item, { confirmStage: stage }) }
    else {
      // Clear before dispatch so a re-entrant command cannot re-arm it.
      service._setRowState(item, { confirmKind: "", confirmStage: 0 })
      service._collapseRow(item, ctx)
      if (kind === "delete") service._runDelete(item)
      else if (!service.handleConfirm(item)) {
        if (item.confirm && typeof item.confirm.command === "string" && item.confirm.command !== "")
          service.runCommand(item.confirm.command, "")
      }
      if (item.close === true) service.close()
      return true
    }
    if (!service.isExpanded(item)) service.setExpanded(item, true)
    return true
  }

  function _runDelete(item) {
    const dc = String(item.delCommand ?? "")
    if (dc === "") return
    const value = item.value !== undefined ? String(item.value) : ""
    if (dc === "@forget") {
      const api = service.frame ? service.dynamicApi(service.frame.id) : null
      if (api && typeof api.forget === "function") api.forget(value)
    } else service.runCommand(dc, value)
  }

  function _deleteConfirmFor(item) {
    return MenuAction.deleteConfirm(item)
  }

  // Grid deletion has no delegate: one direct forget, as before.
  function rowDelete(item, ctx) {
    if (!item || typeof item.delCommand !== "string" || item.delCommand === "") return false
    if (ctx && ctx.view === "grid") {
      service._runDelete(item)
      return true
    }
    return service.rowConfirm(item, "delete", ctx)
  }

  function rowConfirmStatus(item) {
    const st = service.stateOf(item)
    const kind = String(st.confirmKind || "")
    const descriptor = kind === "delete" ? service._deleteConfirmFor(item) : service.confirmFor(item)
    return MenuIpc.confirmStatus(kind, st.confirmStage, descriptor)
  }

  function rowConfirmCancel(item, ctx) {
    if (!item) return false
    service._setRowState(item, { confirmKind: "", confirmStage: 0 })
    service._collapseRow(item, ctx)
    return true
  }

  // --- one activation entry point ------------------------------------------

  function rowActivate(item, ctx) {
    if (!item || !service.rowCanOperate(item, ctx && ctx.ancestors)) return false
    const _wasFiltered = service._actionWasFiltered()
    const callCtx = ctx || {}
    try {
      if (MenuLib.isFlow(item)) {
        service.setExpanded(item, true)
        return true
      }
      const kind = service.confirmKindOf(item)
      if (kind !== "" || service.confirmFor(item)) {
        return service.rowConfirm(item, "activate", callCtx)
      }
      switch (item.type) {
      case "submenu":
        service.rowOpen(item, callCtx)
        return true
      case "toggle":
        service.rowSetToggle(item, !service.isToggleOn(item), callCtx)
        if (item.close === true) service.close()
        return true
      case "action":
        if (callCtx.view === "grid") service.rowRunAction(item, callCtx)
        else service.rowRunAction(item, callCtx)
        return true
      case "select":
        if (!service.rowCanOperate(item, (callCtx.ancestors || []))) return false
        service.rowSetExpanded(item, !service.isExpanded(item), callCtx)
        return true
      case "option":
        service.rowChoose(item, item.value, callCtx)
        return true
      case "number":
      case "range":
      case "text":
        service.rowOpen(item, callCtx)
        return true
      case "group":
      case "expandable":
        // A flat scoped hit is typed as a group so the landing code can
        // walk back to its owner. A click reaches this branch directly,
        // bypassing activateCurrent, so consume it here as well instead of
        // toggling expansion on a copy that vanishes with the filter.
        if (item.scopedResult === true && typeof callCtx.consumeResult === "function") {
          callCtx.consumeResult()
          return true
        }
        if (!item.infoOnly && callCtx.emptyBody !== true)
          service.rowSetExpanded(item, !service.isExpanded(item), callCtx)
        return true
      case "result":
        if (callCtx.consumeResult && typeof callCtx.consumeResult === "function") callCtx.consumeResult()
        else {
          const panel = service.panel || service.probeSource
          if (panel && typeof panel.consumePendingResult === "function") {
            panel.pendingResult = item
            Qt.callLater(panel.consumePendingResult)
          } else service.jumpTo(item.pageId, item.row)
        }
        return true
      }
      return false
    } finally {
      if (_wasFiltered) service._clearActionFilter(item)
    }
  }

  // Run a command template through bash; %v substitutes with `value`.
  function runCommand(template, value) {
    const cmd = MenuLib.substitute(template, value)
    if (cmd.trim() === "") return
    Log.trace("menu", service.tag, "select " + cmd)
    Log.info(service.tag, "exec: " + cmd)
    const proc = procComponent.createObject(service, {
      command: ["/bin/bash", "-c", cmd]
    })
    proc.exited.connect(proc.destroy)
    proc.running = true
  }

  // Run an internal API call spec: "<target> <method> [args...]" with %v
  // substitution in the args. Resolved through the Registry hub - no
  // shell spawn, no external `qs ipc call` round-trip.
  // Standalone apps have no shell Registry facade: their call specs
  // ("audioSettings toggle") route through the vb-shell D-Bus client,
  // the same map the Settings app applies to the shared catalog.
  readonly property var _standaloneAppIds: ({
    audioSettings: true, mediaPlayer: true, canvas: true, paint: true,
    textEditor: true, fileManager: true, mpdPlayer: true, ytMusic: true
  })

  function runCall(spec, value) {
    const call = MenuAction.callSpec(spec)
    if (!call) return
    const args = call.args.map(arg => MenuLib.substitute(arg, value))
    Log.trace("menu", service.tag, "call " + call.target + "." + call.method)
    Log.info(service.tag, "call: " + call.target + "." + call.method)
    if (MenuAction.isStandalone(call.target, service._standaloneAppIds)) {
      Exec.detached(["vb-shell", "app", call.method, call.target].concat(args))
      return
    }
    Registry.call(call.target, call.method, ...args)
  }

  Component {
    id: procComponent

    Process {
      stdout: StdioCollector {}
      stderr: StdioCollector {}
    }
  }
}
