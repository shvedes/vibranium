pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.features.menu
import Vibranium.Common.Core 1.0
import Vibranium.Common.Menu 1.0

// Result landing and keyboard commit/escape chains for the menu card, split
// from MenuPanel along the interaction-boundary. This object owns the
// choreography of activating a search hit (including the verified uid-chain
// walk through live group delegates), the Enter/Escape/Backspace chains and
// the cursor-seat helpers. All shared state stays on MenuPanel and is read
// and written through `panel`; MenuPanel keeps thin forwarders under the
// existing names so the key route, filter bar, row install, Menu singleton
// and probes keep their contracts.
//
// A landing is idempotent by identity: a superseded reveal or a stale uid
// chain never commits a stale seat, and the one handoff animation owns the
// two-phase page switch via MenuPanelResultFade.
Item {
  id: root

  required property var panel
  required property var list
  required property var grid
  required property var focusCtrl
  required property var searchField

  function applyResult(it) {
    const fromH = panel.renderedListH
    if (it.scopedResult) {
      // A filtered nested entry stays on this page. Entry left the filter
      // armed so its rows could fade out; clearing it here restores the full
      // rows under the masked page, then the group branch below walks the
      // chain to the entry's real nesting. No stack reset, no page jump.
      panel._scopedClearByAction = true
      // The filtered card latched the trimmed one-row height. Dropping that
      // latch makes the region read the size actually on screen while the
      // restored rows measure, instead of snapping back to the trimmed size
      // for a frame when the fit lands.
      panel._latchedListH = -1
      panel._handoffReveal = true
      // The restored row set echoes a currentIndex change that is not a
      // gesture; its generic follow would precede the group's own reveal.
      if (list) list.suppressIndexFollow = true
      Menu.clearScoped()
    } else if (!Menu.jumpTo(it.pageId, it.row)) {
      return
    } else {
      panel._searchClearByResult = true
      Menu.clearQuery()
    }
    const reveal = it.type === "group" && !panel.gridMode ? { fromH: fromH } : null
    if (reveal) {
      panel._resultRevealProgress = 0
      panel._resultReveal = reveal
      heightAnim.stop()
      panel._heightAnimating = false
      panel._heightTargetH = -1
      panel._animatedListH = -1
      panel._releaseSlotRegion()
    }
    if (panel.handoffActive) {
      // The same value continues from the switch edge to 1; the page's
      // 0.3-to-1 reveal is a derivation of it, not a second animation.
      panel.handoffInAnim.restart()
    }
    // Emptying the field here starts the placeholder's own Ui.fastMs fade
    // on the same edge as the page reveal; the text control stays
    // transparent until that reveal lands.
    searchField.text = ""
    if (list) {
      if (typeof list.unpinHighlight === "function") list.unpinHighlight()
      list.clearKeepCursor()
    }
    // Submenu results teleport into their menu; action results run
    // right away - search results are commands, not parking spots.
    if (it.type === "submenu" && it.page) {
      // The teleport never displays the parent: the push below supersedes
      // its landing before anything installs, so seed the parent's memory
      // here - the link, uid-anchored with no offset, the way checkpoint
      // saves a filtered landing - and retire its restore. Left alone the
      // parent keeps no memory (checkpoint early-returns on the pending
      // landing jumpTo just armed) and a stale restore-pending, so Back
      // falls back to the raw stack slot instead of the entered link.
      const linkAt = Menu.visibleIndexOfUid(it.pageId, it.uid)
      if (linkAt >= 0) Menu.saveFrame(linkAt, undefined, String(it.uid))
      const vs = Object.assign({}, Menu.viewState)
      delete vs[it.page]
      Menu.viewState = vs
      Menu.endRestore(it.pageId)
      panel.pushPage(it.page)
      return
    }
    if (it.type === "action") {
      // A staged confirmation is the row's dropdown, and the row is where it
      // renders: a hit that carries one lands on its page and arms it there
      // through the row's own activation - the path a browsed row takes -
      // instead of dispatching the action blind and closing the menu.
      if (Menu.confirmFor(it)) {
        const targetUid = it.uid !== undefined && it.uid !== null ? String(it.uid) : ""
        panel.whenSettled((row) => {
          if (row.itm && String(row.itm.uid) === targetUid) row.activate()
        }, (row) => row.confirm !== null && row.itm !== null
          && String(row.itm.uid) === targetUid)
        return
      }
      root.activateItem(it)
      return
    }
    if (it.type === "group") {
      // The hit names the row that opens the dropdown; the query can also name
      // one of its children. Seat that child so redirecting lands on the
      // matching entry instead of leaving the arrow walk to the user.
      // groupSearchResults resolves the child once for both display and
      // landing; a hit that names none opens the group on its first child.
      // A hit on a group's own label carries the group uid directly and no
      // child chain. It still has to land on that row and open it: without a
      // target uid the seating below is skipped and the page opens with an
      // unselected, unexpanded group.
      const targetUid = it.groupUid !== undefined && it.groupUid !== null
        && String(it.groupUid) !== ""
        ? String(it.groupUid)
        : (it.uid !== undefined && it.uid !== null ? String(it.uid) : "")
      if (targetUid !== "" && list) Qt.callLater(function() {
        const idx = Menu.visibleIndexOfUid(it.pageId, targetUid)
        Menu.trace("result.seatPage", { idx: idx, uid: targetUid })
        if (idx < 0) return
        // A scoped flat result restores the page rows under the handoff; the
        // generic land-follow would seat the collapsed row at the viewport
        // top before its slot grows. The expansion below owns that reveal.
        if (it.scopedResult) list.landIndex(idx)
        else list.seat(idx, "land")
      })
      Menu.trace("result.group", {
        label: String(it.label ?? ""), type: String(it.type ?? ""),
        uid: String(it.uid ?? ""), groupUid: String(it.groupUid ?? ""),
        childUids: Array.isArray(it.childUids) ? it.childUids.join("|") : "",
        childUid: String(it.childUid ?? "")
      })
      const chain = Array.isArray(it.childUids) && it.childUids.length > 0
        ? it.childUids.slice()
        : ((it.childUid !== undefined && it.childUid !== null)
          ? [ String(it.childUid) ] : [])
      root.seatUidChain(it, targetUid, chain, reveal)
      return
    }
    // Input rows land focused like every other entry: the query selects the
    // row, not its editor or dropdown. Both were opened on arrival before,
    // which took focus off the row the hit named. A second Enter operates it.
  }

  // The group-chain seating above, shared with model selection: walk the
  // verified uid chain through live group delegates, each level waiting for
  // its own group row to arrive. Kept here because the panel owns the live
  // row tree; the caller only supplies the target and the chain.
  function seatUidChain(it, targetUid, chain, reveal) {
    // The restore after clearing the query can pull the cursor back to the
    // frame's old index. Re-seat the target row on the settled edge, then
    // walk the nested chain by uid. Each level waits for its own group row
    // to arrive and settle instead of retrying a fixed number of turns - a
    // slow install simply holds the waiter until the row is really there.
    function groupUidMatches(row, uid) {
      return !!row && row.isGroup === true && !!row.itm
        && String(row.itm.uid) === uid
    }

    // Seat each level by uid, opening the nested group on the way down.
    // Gated children drop out of the live dropdown, so resolve against
    // what each level actually lists. `rows` holds the group rows already
    // walked; a nested group is read from its parent's loader after the
    // expansion has published its children.
    const seatRows = []
    function seatLevel(n, rows) {
      const r2 = rows[n]
      const expected = n === 0 ? targetUid : chain[n - 1]
      Menu.trace("result.seat", {
        n: n, want: chain[n], expected: expected,
        row: r2 && r2.itm ? String(r2.itm.uid) : "",
        isGroup: !!(r2 && r2.isGroup)
      })
      if (!groupUidMatches(r2, expected)) return
      const kids = r2.groupChildren
      let found = -1
      for (let i = 0; i < kids.length; i++) {
        if (kids[i] && String(kids[i].uid) === chain[n]) { found = i; break }
      }
      if (found < 0) return
      r2.childIndex = found
      if (n + 1 >= chain.length) return
      const childRow = r2._focusedChildRow ? r2._focusedChildRow() : null
      if (!childRow || !childRow.isGroup) return
      childRow.setExpanded(true)
      // A nested group row is hosted inside its parent's loader, never in
      // the page list, so panel.currentRow cannot name it. Walk the live
      // delegate we just expanded instead of waiting for a page row that
      // never arrives.
      rows[n + 1] = childRow
      seatLevel(n + 1, rows)
    }
    // The filter's fit can stay pending while the result's group is open,
    // which would hold a settled waiter shut forever. The restored page
    // rows are installed in this turn; resolve the target by index on the
    // next one instead of waiting on a gate the new opening invalidates.
    Qt.callLater(function() {
      if (reveal && panel._resultReveal !== reveal) return
      // The action-clear retired the filter's fit, but the page's resting
      // size is only known once the restored rows are installed. Commit it
      // before expanding: a claim latched against the one-row trim would
      // size the card to the dropdown instead of to the page.
      if (!reveal) panel._recommitRestingH()
      const idx = Menu.visibleIndexOfUid(it.pageId, targetUid)
      if (idx >= 0 && list) {
        if (list.currentIndex !== idx) list.seat(idx, "land")
        list.forceLayout()
      }
      // A landing owns the whole page: a group left open by the row the
      // user was on before the query has no reason to stay unfolded once
      // the result puts the cursor on a different group.
      panel._collapseOtherOpenRows(targetUid)
      const row = idx >= 0 && list ? list.itemAtIndex(idx) : null
      if (!groupUidMatches(row, targetUid)) {
        if (reveal) {
          panel._clearResultReveal()
          panel._handoffReveal = false
          list.suppressIndexFollow = false
          panel.queueFit(reveal.fromH)
        }
        return
      }
      if (reveal) panel._attachResultReveal(reveal, row)
      const activeReveal = panel._resultReveal
      seatRows[0] = row
      if (list) list.suppressIndexFollow = false
      row.setExpanded(true)
      // The child delegates load in the group's own Loader. One turn after
      // the expansion is enough for the focused child to exist; waiting on
      // the fit here would inherit the filter's still-pending measurement.
      Qt.callLater(function() {
        if (reveal && panel._resultReveal !== activeReveal) return
        seatRows[0] = row
        seatLevel(0, seatRows)
        // A programmatic landing has no gesture to arm the reveal claim.
        // Do it on the settled edge: latching while the projection's fit is
        // still being replaced reads its one-row base and grows the card to
        // the dropdown instead of keeping the restored page's size.
        if (list && idx >= 0) {
          panel.whenSettled(function(row) {
            if (!groupUidMatches(row, targetUid)) return
            if (reveal && panel._resultReveal !== activeReveal) return
            if (reveal) panel._handoffReveal = false
            else panel._recommitRestingH()
            list.autoRevealIndex = idx
            panel._latchClaim()
          })
        }
      })
    })
  }

  function activateCurrent(shift) {
    // A field edit may still be waiting for its deferred publish, and a
    // debounced scoped query may be pending too: apply both now and re-drive
    // activation once the install they queue has landed, so Enter never picks
    // from a row set the field has already left behind.
    const flushedField = panel.flushFieldPublish()
    const flushedScoped = Menu.flushScoped()
    if (flushedField || flushedScoped) {
      Qt.callLater(() => root.activateCurrent(shift))
      return
    }
    // Grid cells: activation dispatches on row type - actions run their
    // command, submenu cells push their target page (category links);
    // nothing else can appear on a well-formed grid page. Holds while
    // filtering too: an emoji query filters within its own grid, and the
    // field's onAccepted routes here - reading the list view then would
    // use an unbound index and swallow Enter.
    if (panel.gridMode) {
      const idx = grid.currentIndex
      if (idx < 0 || idx >= panel.rowsModel.length) {
        viewSettle(Math.max(0, grid.currentIndex))
        return
      }
      const itm = panel.rowsModel[idx]
      if (!itm || itm.selectable === false) {
        viewSettle(Math.max(0, grid.currentIndex))
        return
      }
      if (itm.type === "submenu" && itm.page !== "") {
        panel.pushPage(itm.page)
        return
      }
      root.activateItem(itm)
      return
    }
    const row = list.currentItem
    if (!row) {
      // Transient delegate rebuild (model swap): re-seat the cursor so
      // the very next press lands instead of silently vanishing.
      list.settle(Math.max(0, list.currentIndex))
      return
    }
    const hit = panel.rowsModel[list.currentIndex]
    // A scoped filter keeps panel.searching false, but its nested hits are
    // still flat result copies. They need the same landing path as global
    // results: clearing the filter here restores the full page so the
    // owning group can be opened and the matched child seated. Without it
    // the copy is activated as a plain group and toggles state nobody sees.
    if (panel.searching || (hit && hit.scopedResult === true)) {
      // Route from the merged copy itself - order-proof against any
      // results/rowsModel misalignment. Consume OUTSIDE the input event:
      // jump/push/grabList switch focus mid-delivery otherwise, and the
      // same Enter re-fires on whatever row ends up under the cursor.
      panel.pendingResult = hit
      Qt.callLater(panel.consumePendingResult)
      return
    }
    // Generic confirm (recording stop etc.) lives in same slot as dropdown
    if (row && row.confirmOpen) {
      row.activate()
      return
    }
    if (row.dropdownOpen) {
      row.pickCurrent()
      return
    }
    row.activate()
  }

  // Run one action item outside the Entry pipeline: page-command bundles
  // share plain-action semantics. Pages owned by a service may provide an
  // insert callback for usage/state - it runs alongside the shell command
  // so clipboard/paste still happens via the page's vb-emoji-insert.
  function activateItem(itm) {
    if (!itm || itm.type !== "action") return
    // The semantic dispatch lives in the singleton so a grid cell and a
    // public model action cannot disagree about insert/call/command order.
    // The panel keeps only the view-specific page id.
    Menu.rowRunAction(itm, {
      pageId: panel.currentPageId, view: "grid", origin: "ui"
    })
  }

  function toggleInfoCurrent() {
    const row = list.currentItem
    if (row) row.toggleInfo()
  }

  function escapeChain() {
    // A staged flow owns Escape ahead of the field and the filter: step back
    // one stage, keeping the values already typed in earlier stages.
    const frow = panel.focusedRow()
    if (frow && frow.isFlow && frow.flowIndex > 0
      && typeof frow.backFlow === "function" && frow.backFlow()) return
    // Armed but no character typed: the view never changed, so there is no
    // trim to clear and no seat to hand back. Leave the filter mode itself.
    if (Menu.scopedActive && !panel.scopedSearching) {
      panel.onFieldEdited("")
      focusCtrl.grabList()
      return
    }
    // "/" trigger armed: Esc while typing only de-focuses the box - the
    // query text and the trim both stay, so arrow-key browsing keeps the
    // filtered page. A second Esc (list mode) drops the trim and restores
    // the full page; it never falls through to the cross-page search.
    // Empty input is the exception: there is nothing to keep filtered,
    // so one Esc both de-focuses AND leaves Filter mode instead of
    // parking in list-focus with an empty trim still armed.
    if (panel.scopedSearching) {
      if (panel.mode === "filter" && searchField.text !== "") {
        focusCtrl.grabList()
        return
      }
      panel.onFieldEdited("")
      searchField.text = ""
      focusCtrl.grabList()
      return
    }
    if (panel.searching) {
      panel.onFieldEdited("")
      if (searchField.text !== "") searchField.text = ""
      focusCtrl.grabList()
      return
    }
    // Leaving the filter never closes the menu - Esc hands control back
    // to the rows so browsing can continue.
    if (panel.mode === "filter") {
      focusCtrl.grabList()
      return
    }
    const row = panel.currentRow()
    // Esc peels from the innermost slot outward. Each nested group owns its
    // focused child, so walk that chain to its end before touching an outer
    // row's slot: a group at any depth keeps its own expansion for the next
    // keystroke.
    let deep = row
    const chain = [row ? String(row.itm?.id ?? "") : ""]
    for (let depth = 0; depth < 4 && deep && deep.isGroup
      && typeof deep._focusedChildRow === "function"; depth++) {
      const kid = deep._focusedChildRow()
      if (!kid) break
      // Only an open layer is something Esc can peel. Descending into a
      // focused leaf that has no slot would leave `deep` on a row with
      // nothing to close and fall through to the toplevel row's collapse.
      if (!kid.expanded && !Menu.infoOpen(kid.itm)) break
      deep = kid
      chain.push(String(kid.itm?.id ?? ""))
    }
    Menu.trace("panel.escape", {
      chain: chain.join(" > "),
      deep: deep ? String(deep.itm?.id ?? "") : "",
      deepOpen: !!(deep && (deep.expanded || Menu.infoOpen(deep.itm))),
      topOpen: !!(row && row.expanded)
    })
    if (deep && deep !== row) {
      if (deep.isFlow) {
        // The editor may have already stepped the flow back on this same
        // Escape. Do not fold the row it just reopened.
        if (deep.flowBackConsumed) {
          deep.flowBackConsumed = false
          return
        }
        if (deep.flowIndex > 0 && typeof deep.backFlow === "function"
          && deep.backFlow()) return
      }
      if (Menu.infoOpen(deep.itm)) {
        Menu.setInfo(deep.itm, false)
        return
      }
      if (deep.expanded) {
        deep.collapse()
        return
      }
    }
    // An open ctrl+i description is the outermost layer on this row -
    // Esc peels it first, before touching expansions or the stack.
    if (row && Menu.infoOpen(row.itm)) {
      Menu.setInfo(row.itm, false)
      return
    }
    // A staged flow's text stage handles Esc in its own field; the select
    // stage has no field to swallow the key, so without this step Esc folds
    // the whole wizard instead of returning to the previous stage (e.g.
    // from "generate / enter" back to the filename input).

    if (row && row.expanded) {
      row.collapse()
      return
    }
    if (Menu.stack.length > 1) {
      Menu.pop()
      focusCtrl.grabList()
      return
    }
    Menu.close()
  }

  // Backspace with empty input leaves Filter mode the way Esc with empty
  // input does - but it never pops the stack or closes the menu. Fires only
  // from the field (InputField.backspaceEmpty), so the field is empty here
  // by construction; the scoped trim is still armed (empty query shows the
  // full page), which is exactly what has to go.
  function backspaceEmptyChain() {
    if (Menu.scopedActive && !panel.scopedSearching) {
      panel.onFieldEdited("")
      focusCtrl.grabList()
      return
    }
    if (panel.scopedSearching) {
      panel.onFieldEdited("")
      if (searchField.text !== "") searchField.text = ""
      focusCtrl.grabList()
      return
    }
    if (panel.searching) {
      panel.onFieldEdited("")
      if (searchField.text !== "") searchField.text = ""
      focusCtrl.grabList()
      return
    }
    if (panel.mode === "filter") {
      focusCtrl.grabList()
      return
    }
  }

  // End jumps. Both branches ask the same edge scan, so Home and End cannot
  // land on different rows.
  //
  // The grid branch is GridList's own. The list branch is not List.jumpEnd's:
  // that one re-seats through the center-lock follow, which puts a jumped-to
  // row in the middle of the viewport, while the reveal keyboard steps get
  // here want Home top-visible and End bottom-visible instead of stranding
  // the cursor past the edge. The edge scan is shared (MenuLib), the landing
  // is this panel's.
  function jumpEnd(last) {
    if (panel.rowsModel.length === 0) return
    if (panel.gridMode) {
      grid.jumpEnd(last)
      return
    }
    const target = MenuLib.selectableEdge(panel.rowsModel, root.isSelectableIndex, last)
    if (target >= 0) {
      list.seat(target, "step")
      list.reveal(target)
    }
  }

  function isSelectableIndex(index) {
    const m = panel.rowsModel
    if (index < 0 || index >= m.length) return false
    return m[index].selectable === true && !Menu.isDisabled(m[index])
      && !Menu.isUnavailable(m[index])
  }

  // Nearest row that can take the cursor: forward first, then back, like the
  // ends scan. A remembered or requested seat can name a store-gated row whose
  // condition stopped holding while the cursor was elsewhere.
  function seatableNear(index) {
    const n = panel.rowsModel.length
    if (n === 0) return -1
    const start = Range.clamp(Math.round(index), 0, n - 1)
    for (let i = start; i < n; i++) {
      if (root.isSelectableIndex(i)) return i
    }
    for (let i = start - 1; i >= 0; i--) {
      if (root.isSelectableIndex(i)) return i
    }
    return -1
  }

  // A store write or guard verdict can strand the cursor on a row that just
  // went muted. The row stays installed (it only turns muted), so no install
  // moves the cursor: step to the next row that can take it, forward first,
  // else back.
  function seatPastUnavailable() {
    const idx = panel.gridMode ? grid.currentIndex : list.currentIndex
    if (idx < 0 || idx >= panel.rowsModel.length) return
    if (root.isSelectableIndex(idx)) return
    const rows = panel.rowsModel
    let target = -1
    for (let i = idx + 1; i < rows.length && target < 0; i++) {
      if (root.isSelectableIndex(i)) target = i
    }
    for (let i = idx - 1; i >= 0 && target < 0; i--) {
      if (root.isSelectableIndex(i)) target = i
    }
    if (target < 0) return
    if (panel.gridMode) grid.settle(target, false)
    else list.seat(target, "step")
  }

  function focusIndex(index) {
    if (!root.isSelectableIndex(index)) return false
    if (panel.gridMode) grid.currentIndex = index
    else list.seat(index, "click")
    return true
  }

  // Apply a model-side selection to the active primary panel. This seats the
  // row and its verified ancestor chain; it never commits a value. The
  // singleton owns the guard verdict and the expansion, the panel owns the
  // view mechanics (list/grid seat, group chain, settle).
  function applyModelSelection(item, page, ancestors) {
    if (!Menu.open || !item) return false
    const chain = (ancestors || []).map(a => String(a.uid)).filter(u => u !== "")
    const pageId = page && page.id ? String(page.id) : Menu.pageId
    if (panel.gridMode) {
      const idx = panel.indexOfUid(item.uid)
      if (idx < 0) return false
      return root.focusIndex(idx)
    }
    if (chain.length > 0 && Array.isArray(item.children) === false) {
      // A nested child: use the same uid-chain walk a search result uses.
      const proxy = {
        pageId: pageId, uid: String(chain[0]),
        groupUid: String(chain[0]),
        childUid: String(item.uid),
        childUids: chain.slice(1).concat([String(item.uid)]),
        label: String(item.label ?? "")
      }
      root.seatUidChain(proxy, String(chain[0]), proxy.childUids)
      return true
    }
    const idx = Menu.visibleIndexOfUid(pageId, item.uid)
    if (idx < 0) return false
    return root.focusIndex(idx)
  }
}
