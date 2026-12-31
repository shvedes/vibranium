pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Quickshell.Io

import "../../common/text/UnitIpc.js" as UnitIpc
import Vibranium.Common.Core 1.0
import Vibranium.Common.Ui 1.0

// Diagnostic and debug IPC surface for the Menu singleton (`vb-shell menu
// <verb>` and the live suites). All state reads and writes go through the
// owning `service` (Menu), which retains the production gateway closures
// and its IpcRouter registration; this component only translates debug
// verbs into owner actions and live view introspection.
Item {
  id: root
  // Owner of bundles, stack, query, guard and row state.
  required property var service

  // Live list the debug verbs drive. listView is the panel's alias for
  // the list renderer; the grid twin answers the same cursor contract.
  function _debugList() {
    const panel = service.probeSource
    if (!panel) return null
    if (panel.listView) return panel.listView
    if (panel.list) return panel.list
    return null
  }

  IpcHandler {
    target: "menu"
    function help(command: string): string {
      return UnitIpc.help("menu", "Menu", "Open and control menu bundles", [
        { name: "back", help: "go back one page" },
        { name: "close", help: "close the menu" },
        { name: "debugActivate", help: "activate the current row" },
        { name: "debugBeginScoped", help: "arm the in-page \"/\" filter" },
        { name: "debugDynamicPage", help: "(json) inject and land a dynamic page" },
        { name: "debugEditorText", help: "(text) type into the focused row editor" },
        { name: "debugFlow", help: "(uid) stage and values of one flow record" },
        { name: "debugMove", help: "(dir) move the cursor" },
        { name: "debugMoveOption", help: "(dir) move the current row option" },
        { name: "debugRows", help: "current page rows as JSON" },
        { name: "debugSeatUid", help: "(uid) land the cursor on a row by uid" },
        { name: "debugSetCurrentIdx", help: "(idx) debug: set current index" },
        { name: "debugState", help: "debug snapshot" },
        { name: "dump", help: "loaded bundle as JSON" },
        { name: "dumpRows", help: "(pageId) resolved row model as JSON" },
        { name: "open", help: "(json) open with a bundle" },
        { name: "openFile", help: "(path) load a bundle file and show its entry page" },
        { name: "toggle", help: "(json) open/close" },
        { name: "toggleFile", help: "(path) toggle a bundle file" },
      ], command)
    }
    function ping(): string { return "pong" }

    function open(json: string): string {
      return service.openJson(json) ? "ok" : "error"
    }

    function openFile(path: string): string {
      return service.openFile(path) ? "ok" : "error"
    }

    function close(): string {
      service.close()
      return "ok"
    }

    function toggle(json: string): string {
      if (service.open) { service.close(); return "ok" }
      return service.openJson(json) ? "ok" : "error"
    }

    function toggleFile(path: string): string {
      // Delegated rather than re-implemented: the root's own toggle knows the
      // page it was opened with, so the same path closes and a different one
      // switches. A local `if (open) close` here turned every cross-page
      // keybind into a close.
      return service.toggleFile(path) ? "ok" : "error"
    }

    function back(): string {
      return service.back() ? "ok" : "error"
    }

    function debugResetFlow(): string {
      service._flow = ({})
      service.rev++
      return "reset"
    }

    // Live contract verbs for the dynamic-page boundary. They drive the same
    // page build, model-seat, editor and flow stores as the UI; none of them
    // write a setting or add a production route. `debugDynamicPage` takes
    // { items: [raw rows], seat: uid } and republishes the whole page by id,
    // the way a service owner does.
    function debugDynamicPage(json: string): string {
      let spec
      try { spec = JSON.parse(json) } catch (e) { return "bad json" }
      const rows = spec && Array.isArray(spec.items) ? spec.items : []
      if (!service.open) {
        const host = { title: "Flow contract", menus: [{
          id: "flow-host", label: "Flow contract",
          items: [{ id: "anchor", type: "action", label: "Anchor", command: "true" }]
        }] }
        if (!service.openJson(JSON.stringify(host))) return "open failed"
      }
      const page = service.buildDynamicPage("flow-contract", "Flow contract", 0, rows, {})
      if (!service.injectPage(page, null, false)) return "inject failed"
      const uid = spec && typeof spec.seat === "string" ? spec.seat : ""
      const found = uid !== "" ? service._locate(uid) : null
      // A nested uid rides on its top-level ancestor for the page seat.
      const seatUid = found && found.ancestors.length > 0
        ? String(found.ancestors[0].uid) : uid
      const at = seatUid !== "" ? service.visibleIndexOfUid("flow-contract", seatUid) : 0
      if (at < 0) return "no seat"
      return service.jumpTo("flow-contract", at) ? "seated " + at : "jump failed"
    }

    // debugText's key route is swallowed while a row editor owns focus. The
    // focused InputField's own type is the pipeline a typist reaches, so
    // the suite writes through it and never through a detached text property.
    function debugEditorText(text: string): string {
      const panel = service.panel || service.probeSource
      if (!panel) return "no panel"
      function find(node, test, depth) {
        if (!node || depth > 40) return null
        if (test(node)) return node
        const kids = node.children || []
        for (let i = 0; i < kids.length; i++) {
          const hit = find(kids[i], test, depth + 1)
          if (hit) return hit
        }
        return null
      }
      const focusedField = node => node !== panel.searchField
        && node.focused === true && typeof node.type === "function"
      let field = find(panel, focusedField, 0)
      if (!field) {
        const shell = find(panel, node => typeof node.takeFocus === "function"
          && typeof node.commitNow === "function"
          && node.debugEditorHost !== undefined, 0)
        if (!shell) return "no editor"
        shell.takeFocus()
        field = find(panel, focusedField, 0)
      }
      if (!field) return "no focused editor"
      const s = String(text ?? "")
      field.type(s)
      return "typed " + s.length
    }

    // Flow state is keyed by uid and lives outside the row store, so a
    // republish either keeps it (same uid) or leaves the new uid at stage 0.
    function debugFlow(uid: string): string {
      const key = String(uid ?? "")
      const st = service._flow[key]
      return JSON.stringify({
        uid: key,
        exists: st !== undefined,
        index: st ? Number(st.index) || 0 : 0,
        values: st && st.values ? st.values : {},
        visited: st && Array.isArray(st.visited) ? st.visited : [],
        ready: !!(st && st.ready === true),
        listed: !!service.itemByUid(key),
        expanded: key !== "" && service.isExpanded({ uid: key })
      })
    }

    // Land the cursor on a nested row by uid, with its ancestor chain open.
    function debugSeatUid(uid: string): string {
      const found = service._locate(String(uid ?? ""))
      if (!found) return "no row"
      service.setExpandedBatch(found.ancestors, true)
      const panel = service.panel || service.probeSource
      if (!panel || typeof panel.applyModelSelection !== "function") return "no panel"
      return panel.applyModelSelection(found.item, found.page, found.ancestors)
        ? "seated" : "not in view"
    }

    function debugTrace(on: string): string {
      service.traceEnabled = on === "on" || on === "1" || on === "true"
      return service.traceEnabled ? "on" : "off"
    }

    // Force motion on or off independently of the system setting.
    function debugAnims(mode: string): string {
      const on = mode === "on" || mode === "1" || mode === "true"
      MotionPolicy.debugForceOn = on
      MotionPolicy.debugDisabled = !on
      return MotionPolicy.enabled ? "on" : "off"
    }

    function restoreAnims(): string {
      MotionPolicy.debugForceOn = false
      MotionPolicy.debugDisabled = false
      return MotionPolicy.enabled ? "system-on" : "system-off"
    }

    // Frame sampler for the live live trace suite. One verb arms, one marks the
    // phase a frame belongs to, one returns the recorded ring.
    function debugDeep(on: string): string {
      const panel = service.panel
      if (!panel) return "no panel"
      return (on === "on" || on === "1" || on === "true")
        ? panel.deepStart("") : panel.deepStop()
    }

    function deepPhase(name: string): string {
      const panel = service.panel
      if (!panel) return "no panel"
      return panel.deepMark(name)
    }

    // Chunked because one IPC reply cannot carry 600 full frame records.
    function probeDeep(from: int, count: int): string {
      const panel = service.probeSource || service.panel
      const at = Math.max(0, Number(from) || 0)
      const take = Math.max(1, Math.min(Number(count) || 20, 30))
      return panel ? panel.deepFramesJson(at, take) : "[]"
    }

    // Drive literal characters through the same key route a typist uses, so
    // an open editor receives them instead of the global search field.
    function debugText(text: string): string {
      const panel = service.panel
      if (!panel) return "no panel"
      const s = String(text ?? "")
      for (let i = 0; i < s.length; i++) {
        const ch = s[i]
        const code = ch === " " ? Qt.Key_Space
          : ch >= "0" && ch <= "9" ? Qt.Key_0 + (ch.charCodeAt(0) - 48)
          : Qt.Key_A + (ch.toLowerCase().charCodeAt(0) - 97)
        panel.handleKey({ key: code, modifiers: 0, text: ch, accepted: false })
      }
      return "text " + s.length
    }

    function debugAutoMove(dir: int): string {
      const panel = service.panel
      if (!panel || typeof panel.moveSelection !== "function") return "no panel"
      panel.moveSelection(dir, true)
      return "moved " + dir
    }

    function debugChildMove(dir: int): string {
      const panel = service.panel
      if (!panel || typeof panel.moveSelection !== "function") return "no panel"
      panel.moveSelection(dir)
      return "moved " + dir
    }

    function debugActivatePanel(): string {
      const panel = service.panel
      if (!panel || typeof panel.activateCurrent !== "function") return "no panel"
      panel.activateCurrent()
      return "ok"
    }

    function debugEscape(): string {
      const panel = service.panel
      if (!panel || typeof panel.escapeChain !== "function") return "no panel"
      panel.escapeChain()
      return "ok"
    }

    function debugType(text: string): string {
      const panel = service.panel
      if (!panel) return "no panel"
      // The field's own pipeline is the one writers use: it performs the
      // idempotent assignment and emits edited, which reaches the panel's
      // deferred publish. Writing.text behind it left the field and the
      // applied query describing two different searches.
      panel.searchField.type(String(text ?? ""))
      return "typed " + JSON.stringify(text)
    }

    function debugBeginScoped(): string {
      service.beginScoped()
      const panel = service.panel
      if (panel) panel.searchField.text = ""
      return "scoped"
    }

    function debugSetQuery(q: string): string {
      const text = String(q ?? "")
      const panel = service.panel
      if (panel) panel.searchField.type(text)
      else service.setQuery(text)
      return "query=" + text
    }

    function debugInfo(): string {
      const panel = service.panel
      if (!panel || typeof panel.toggleInfoCurrent !== "function") return "no panel"
      panel.toggleInfoCurrent()
      return "ok"
    }

    function debugKey(name: string): string {
      const panel = service.panel
      if (!panel || !panel._keyCodes || panel._keyCodes[name] === undefined) return "no key"
      const event = { key: panel._keyCodes[name], modifiers: 0, text: "", accepted: false }
      panel.handleKey(event)
      return name + " -> " + (event.accepted ? "accepted" : "passed")
    }

    function debugSetCurrentIdx(idx: int): string {
      // Route the IPC verb through the panel's seat so a programmatic jump
      // gets lease preemption, a highlight sweep and a live follow like a
      // browsed step. The panel's debugSetCurrentIdx owns list.seat(idx,"step").
      const panel = service.panel || service.probeSource
      if (panel && typeof panel.debugSetCurrentIdx === "function") {
        const now = panel.debugSetCurrentIdx(idx)
        return "set to " + idx + " now " + now
      }
      // Headless probe callers without a panel still get a raw seat.
      if (service.probeSource && service.probeSource.list) {
        service.probeSource.list.currentIndex = idx
        return "set to " + idx + " now " + service.probeSource.list.currentIndex
      }
      return "no probeSource"
    }

    function debugMove(dir: int): string {
      const list = service._debugList()
      if (!list || list.count === undefined) return "no probeSource"
      const next = list.count > 0 ? Range.clamp(list.currentIndex + dir, 0, list.count - 1) : 0
      // The relative step keeps its clamp but seats through the panel so the
      // cursor glides with the same contract as debugSetCurrentIdx.
      const panel = service.panel || service.probeSource
      if (panel && typeof panel.debugSetCurrentIdx === "function") {
        panel.debugSetCurrentIdx(next)
        return "moved to " + next
      }
      list.currentIndex = next
      return "moved to " + next
    }

    function debugMoveOption(dir: int): string {
      const panel = service.panel
      if (!panel || typeof panel.currentRow !== "function") return "no option row"
      const row = panel.currentRow()
      if (!row || typeof row.moveOption !== "function") return "no option row"
      // Same route as the human side arrow: the row owns grid stride, an
      // open child dropdown and group children. A raw optionIndex write
      // could reach a state no key press produces.
      if (row.moveOption(dir * row.optionColumnStride)) return "option moved"
      panel.stepCurrent(dir)
      return "stepped"
    }

    function debugActivate(): string {
      const list = service._debugList()
      const row = list ? list.currentItem : null
      if (row && typeof row.activate === "function") {
        row.activate()
        return "ok"
      }
      return "error"
    }

    // Current page rows for headless inspection: (id, kind, label).
    function debugRows(): string {
      const pg = service.pageById(service.frame ? service.frame.id : "")
      if (!pg) return "[]"
      const rows = []
      for (let i = 0; i < pg.items.length; i++) {
        const it = pg.items[i]
        if (!service.isListed(it)) continue
        rows.push({
          id: it.id ?? "",
          kind: it.type ?? "",
          label: it.label ?? "",
          available: !service.isUnavailable(it)
        })
      }
      return JSON.stringify(rows)
    }

    // Full normalized structure for debugging merges and guards.
    function dump(): string {
      if (!service.bundle) return "{}"
      const pages = []
      for (let i = 0; i < service.bundle.pages.length; i++) {
        const p = service.bundle.pages[i]
        const items = []
        for (let j = 0; j < p.items.length; j++) {
          const it = p.items[j]
          items.push({
            uid: it.uid,
            id: it.id,
            type: it.type,
            label: it.label,
            visible: service.isVisible(it),
            listed: service.isListed(it),
            available: !service.isUnavailable(it),
            disabled: service.isDisabled(it),
            checked: service.isChecked(it)
          })
        }
        pages.push({
          id: p.id,
          title: p.label,
          layout: p.layout,
          items: items
        })
      }
      return JSON.stringify(pages)
    }

    // Resolved row model for one page: (id, kind, label, checked, hint).
    // Label rides along because most bundle rows have an empty id; without
    // it the phase G baseline cannot tell rows apart. Same
    // visibility/confirm resolution the panel renders with.
    function dumpRows(pageId: string): string {
      const pg = service.pageById(pageId)
      if (!pg) return "[]"
      const rows = []
      for (let i = 0; i < pg.items.length; i++) {
        const it = pg.items[i]
        if (!service.isListed(it)) continue
        const cf = service.confirmFor(it)
        rows.push({
          id: it.id ?? "",
          kind: it.type ?? "",
          label: it.label ?? "",
          checked: service.isToggleOn(it) || service.isChecked(it),
          available: !service.isUnavailable(it),
          hint: cf ? cf.hint : ""
        })
      }
      return JSON.stringify(rows)
    }

    function status(): string {
      return JSON.stringify({
        visible: service.visible,
        depth: service.stack.length,
        page: service.frame ? service.frame.id : "",
        query: service.query,
        guards: Object.keys(service.guardWhen).length + "/" + Object.keys(service.guardChecked).length + "/" + Object.keys(service.guardDisabled).length
      })
    }

    // Live view introspection: what the cursor row actually reports.
    function probe(): string {
      return service.probeSource ? service.probeSource.probeSnapshot() : "{}"
    }

    function debugState(): string {
      return JSON.stringify({
        viewState: service.viewState,
        pendingSel: service.pendingSel,
        stack: service.stack,
        bundleEntry: service.bundle ? service.bundle.entry : "",
        rev: service.rev
      })
    }
  }
}
