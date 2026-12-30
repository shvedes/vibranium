pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.common
import qs.features.menu
import Vibranium.Common.Ui 1.0

// Row installation, coalesced queueing, the row-motion latch and open-slot
// lookup for the menu card. Split from MenuPanel and MenuPanelRowSync along
// the model-write boundary: the panel still owns all row state, while this
// object owns the rowsMotionTimer (armed only by the install plan's glide
// verdict) and the install/queue choreography. `rowSync` is the sibling that
// resolves the plan and the keyed candidate.
Item {
  id: root

  required property var panel
  required property var list
  required property var listBox
  required property var grid
  required property var searchField
  required property var widthAnim
  required property var rowSync

  readonly property alias rowsMotionTimer: rowsMotionTimer

  function _installRows(records, plan, generation, sameTurn) {
    if (generation !== panel._pendingGen) return
    // Motionless installs wait for the previous motionless write to land
    // (see _quiesceReady); motion installs proceed as before. Held payloads
    // re-queue through the normal coalescing, so the latest wins.
    // A same-turn page install is one wholesale replacement with its own swap
    // window; holding it for the previous motionless write is what leaves the
    // outgoing page's rows painted in the new box on back navigation.
    if (!plan.glide && sameTurn !== true && !panel._quiesceReady()) {
      panel._queueRows(records, plan, true)
      return
    }
    panel._releaseSwap()
    // The plan answers row motion for the whole install; a wholesale one
    // has already answered no, so publishing it here needs no second test.
    panel.syncAnimated = plan.glide
    // A seat a navigation already owns: the push armed it and its landing
    // seat is the only answer for this row set. It is read before the write,
    // because a row set arriving under it must not put the cursor anywhere of
    // its own (see both branches below).
    const navSeat = Menu.pendingSel >= 0

    if (!plan.wholesale) {
      panel._clearCursorForSwap(records)
      // A projection is a new row set, not a delta: the view goes to the
      // head before the write, so the model change has no old offset to
      // anchor to. Anchoring while scrolled is what leaves an origin gap
      // (originY) above row 0 - the empty space a re-ranked search opens
      // over, with the head row pushed down by the offset it remembered.
      // Both projections seat the head on every keystroke. A filter is a trim,
      // so the cursor stays on the top result while the rows under it shrink
      // away - the conventional filter behavior. The row held at arm time is
      // remembered separately (see _scopedReturn*) and given back on clear.
      if (panel.searching || panel.scopedSearching) panel.seatFilteredHead()
      if (!panel._sameRecords(records)) {
        panel._writeRecords(records,
          !navSeat && !panel.searching && !panel.scopedSearching
          && !panel._searchReturnPending)
        if (plan.glide) panel._quiesceDisarm()
        else panel._quiesceArm()
      }
      if (generation !== panel._pendingGen) return
      // A re-ranked projection has no cursor worth keeping: the write holds
      // the current ITEM and only shifts its index, so a cursor parked on a
      // hit that survived the re-rank followed it down the ranking - often
      // past the fold, leaving the selection bar nowhere near the row the
      // user just typed. Both projections seat the head here, where the new
      // order is already installed.
      if (panel.searching || panel.scopedSearching) panel.seatFilteredHead()
      // A launch still settling. The launch wants the head of the row set as
      // it stands, and the head is what a re-seat names - a dead link coming
      // back or a guard verdict landing above the head leaves the highlight
      // one row too low with nothing left to correct it, so the wholesale
      // path already re-asserts, and the summons that break are exactly the
      // ones whose last install is this one. Deferred, because the view
      // applies the array swap after this returns.
      else if (panel._summonSeat) Idle.run(() => panel._reseatFrameSel(), 2)
      // A page change whose rebuild was superseded by an in-place install -
      // the push is queued, and the page's own owner recomposes behind it
      // (the font page's current-font read). The wholesale path would have
      // consumed the navigation seat; this one landed instead, so it does.
      // Deferred for the same reason as the re-seat above.
      else if (navSeat) Idle.run(() => panel.applyFrameState(), 2)
      // A reveal with no launch in it: a showIf verdict, a guard verdict, a
      // "/" filter. The row set moved under the cursor, and the cursor goes
      // with the row it was on: the row that appeared or disappeared above
      // it must not move it, and the row it was on must not be lost. The
      // view owns that - a replaced model takes the cursor with it, and
      // List gives the row back by identity.
      panel.queueFit()
      return
    }

    // The same answer as the incremental path above: park the view at the
    // head before the write, so the swap captures and restores the top
    // rather than the offset the previous query was scrolled to.
    if (panel.searching || panel.scopedSearching) panel.seatFilteredHead()
    panel._swapGen++
    const g = panel._swapGen
    const sameContent = panel._sameRecords(records)
    if (!sameContent) {
      list.beginSwap()
      panel._swapping = true
      // The pending generation describes the swap that is actually running.
      // Set for an install that begins no swap it is a claim nobody retires,
      // and the deferred release below then stamps a swap-recency window on a
      // write that replaced nothing.
      panel._swapPendingGen = generation
    }
    panel._clearCursorForSwap(records)
    if (!sameContent) {
        // The same answer as the incremental path above: the search
        // projections seat the head of the new order instead of keeping
        // the cursor's row, so they do not ask the view to keep it.
        panel._writeRecords(records, !panel.searching && !panel.scopedSearching
          && !panel._searchReturnPending)
        // Wholesale never glides, so every write here arms the handshake.
        panel._quiesceArm()
        // The summon's own install: the deferred fit below lands three turns
        // after the card is already on screen, so the region held a
        // provisional height and the card grew once - on the first open of a
        // page and never again, because a later open installs nothing. The
        // show gate has not released, so no click can have opened a row; with
        // nothing open and nothing closing, the model height is final.
        if (!panel.shown && !panel.searching && !panel.scopedSearching
          && panel.expansionNeedH <= 0 && !Menu.slotClosing) panel.fitFromModel()
      }

    // A page swap owns the whole frame: it is one wholesale replacement, so
    // there is no outgoing highlight to hand off and recomputeRows has already
    // run the fit in this turn. Closing the swap here (instead of two or three
    // turns later) is what stops the card from painting a held highlight and
    // re-fitting itself across several frames. The only thing left for a later
    // turn is the re-seat safety net, which is invisible when it lands on the
    // row the same-turn seat already chose.
    if (sameTurn === true) {
      if (panel._swapping) {
        panel._swapping = false
        panel._swapPendingGen = -1
        list.endSwap()
      }
      // A search install also comes through this same-turn branch. The seat
      // saved at entry belongs to the EXIT install, not to the keystrokes
      // that build the projection: consuming it here left the erase with no
      // saved seat, so the page restore kept the result row by identity for
      // a frame (the Reload flash) before another seat corrected it.
      const leavingSearch = !panel.searching
      // A result landing owns the page cursor. Its query clear still comes
      // through this edge, but there is no saved seat to restore: keep the
      // whole restore block (fit recommit, settle waiter, re-seat) out of
      // the landing's way and let the navigation's pending seat win.
      const restoreSeat = leavingSearch && !panel._searchClearByResult
      const returnIdx = restoreSeat ? panel._searchReturnIdx : -1
      const returnY = restoreSeat ? panel._searchReturnY : -1
      if (leavingSearch) {
        panel._searchReturnIdx = -1
        panel._searchReturnY = -1
        panel._searchReturnUid = ""
      }
      if (panel.searching || panel.scopedSearching) panel.seatFilteredHead()
      else {
        if (typeof list.unpinHighlight === "function") list.unpinHighlight()
        list.clearKeepCursor()
        // A search restore installs the page's rows through this same-turn
        // branch. Arming the claim here would let pursuit read the projection's
        // transient short viewport and scroll a row that was already in view;
        // the fit sizes the card from the restored rows in this turn. With no
        // saved seat to honour, the ordinary path still arms immediately.
        if (returnIdx < 0) panel._rearmOpenSlot()
      }
      Idle.run(() => {
        // A result landing owns the page cursor. Re-asserting the page's
        // remembered frame here would pull the cursor off the row the
        // navigation just seated, one turn after it lands.
        if (!panel._searchClearByResult) panel._reseatFrameSel()
        if (panel.searching) {
          panel._restoreSeatPending = false
          return
        }
        // The frame does not always hold this page's seat. When the row held
        // at search entry is still expanded, restore the cursor and the scroll
        // offset: the bar is the slot's only background, and the offset keeps
        // the unfolded list inside the viewport.
        if (returnIdx >= 0 && returnIdx < panel.rowsModel.length) {
          const it = panel.rowsModel[returnIdx]
          if (it && (Menu.isExpanded(it) || Menu.infoOpen(it))) {
            if (returnY >= 0) list.restoreAt(returnIdx, returnY)
            else if (list.currentIndex !== returnIdx) list.seat(returnIdx, "land")
          }
        }
        if (returnIdx >= 0) {
          // A fit queued by the projection can never settle while an open
          // slot holds expansionNeedH above zero. Retire it here: the
          // restored model is the final size, and committing it directly is
          // what lets the claim arm against the viewport the page will show.
          panel._fitPending = false
          panel._fitGen++
          panel._recommitRestingH()
          panel._restoreSeatPending = false
          // Arm the claim only when the restored card has stopped moving.
          // Arming against the projection's short viewport seats the row
          // past its saved offset and leaves the page scrolled wrong.
          panel.whenSettled(function() {
            // A result can clear the query and land on another page, or on a
            // different row of the same page. Either way the landing owns the
            // cursor; the seat saved at search entry belongs to an intent the
            // result superseded.
            if (panel._searchClearByResult
              || (panel._searchReturnPage !== ""
                && Menu.frame && Menu.frame.id !== panel._searchReturnPage)) {
              panel._searchReturnPage = ""
              list.dropKeepRow()
              panel._finishModeRestore()
              panel._searchClearByResult = false
              return
            }
            panel._searchReturnPage = ""
            panel._finishModeRestore()
            panel._rearmOpenSlot()
            panel._followSlotRow()
            panel._latchClaim()
            if (returnY >= 0) list.restoreAt(returnIdx, returnY)
            list.dropKeepRow()
          }, function(row) {
            return panel._modeRestoreSettled(row, returnIdx,
              panel._searchReturnPage, panel._searchClearByResult)
          })
        }
      }, 2)
      return
    }

    Idle.run(() => {
      if (panel._swapGen !== g || panel._pendingGen !== generation) {
        if (panel._swapGen === g) panel._releaseSwap()
        panel._reseatFrameSel()
        return
      }
      if (panel.searching || panel.scopedSearching) panel.seatFilteredHead()
      Qt.callLater(() => {
        if (panel._swapGen !== g || panel._pendingGen !== generation) {
          if (panel._swapGen === g) panel._releaseSwap()
          panel._reseatFrameSel()
          return
        }
        if (panel._swapping) {
          panel._swapping = false
          panel._swapPendingGen = -1
          list.endSwap()
        }
        if (panel._swapGen !== g || panel._pendingGen !== generation) {
          panel._reseatFrameSel()
          return
        }

        // The restore install is a separate pass from the rev that cleared
        // the claim; re-derive it here so the fit reads the restored rows.
        if (!panel.searching && !panel.scopedSearching) panel._rearmOpenSlot()
        panel.queueFit()
        if (!panel.searching && !panel.scopedSearching) {
          panel.applyFrameState()
          if (list && typeof list.unpinHighlight === "function") list.unpinHighlight()
          if (list) list.clearKeepCursor()
        }
        // The install's own landing, checked once more - but on a later
        // turn, because that is when the moves land. applyFrameState seats
        // the row it was asked for, yet the view carries the cursor across
        // the moves this install just published, and the view applies
        // its diff after the install returns: re-asserting here is right for
        // an instant and the cursor is out of it again by the next one. The
        // bail paths above cover an install that never got this far.
        Idle.run(() => panel._reseatFrameSel(), 2)
      })
    }, 2)
  }

  function _queueRows(records, plan, defer, sameTurn) {
    if (records === null) {
      panel._invalidatePendingRows()
      return
    }
    panel._pendingCandidate = records
    panel._pendingPlan = plan
    panel._pendingGen++
    if (panel._swapping && panel._swapPendingGen !== panel._pendingGen)
      panel._releaseSwap()
    // A page swap takes over a still-queued install: its own flush would land
    // the new candidate a turn late. The superseded closure returns on the
    // cleared latch below, so only this turn writes.
    if (panel._rowsPending && sameTurn !== true) return
    panel._rowsPending = true
    const flush = () => {
      if (!panel._rowsPending) return
      const generation = panel._pendingGen
      const candidate = panel._pendingCandidate
      const install = panel._pendingPlan
      panel._pendingCandidate = null
      panel._pendingPlan = null
      panel._rowsPending = false
      if (candidate === null || generation !== panel._pendingGen) return
      // Search projections flush in this turn through the `searching` term
      // below, not through the caller's sameTurn flag. Carry that decision
      // into the install so a wide ranked set gets the same-turn swap close
      // and seat as a page swap instead of the multi-turn finalize.
      const installNow = sameTurn === true || panel.searching || panel.scopedSearching
      panel._installRows(candidate, install, generation, installNow)
    }
    // A page swap, like a search projection, installs in this turn instead of
    // on the next event-loop hop. recomputeRows has already published
    // rowsModel and resized the card synchronously, so deferring only the
    // view's model paints the resized window with the outgoing page's rows
    // for a frame - visible on cold boot (no slide tween) and on back
    // navigation, where the short submenu's rows sit in the taller card.
    // Search is already a Qt.callLater turn out of the field's text-change
    // signal; navigation runs from the page-id handler, and neither writes
    // the property that triggered it. A write the quiesce handshake has not
    // settled still defers, through the forced path in _installRows, so
    // back-to-back installs cannot strand delegates.
    if (defer !== true && (sameTurn === true || panel.searching || panel.scopedSearching)) {
      flush()
      return
    }
    Idle.run(flush)
  }
  function syncRowsList(candidate, plan, records, sameTurn) {
    const keyed = records === undefined ? panel.keyedRows(candidate) : records
    if (keyed === null) {
      panel._invalidatePendingRows()
      return false
    }
    // The last resolved plan, for the probe: a row set that stopped
    // animating is otherwise indistinguishable from one that never
    // changed, and those are different bugs in different places.
    panel._lastSyncPlan = plan
    // Only a wholesale install loses the cursor, so only it needs the
    // remembered seat protected from the tracking a model change
    // triggers. An incremental apply keeps the current item and shifts
    // its index, which is the correct answer for a row set that gained
    // or lost entries above the cursor; re-seating from the saved index
    // there moved the cursor onto a different row. Latching only real
    // swaps also keeps a content delta from parking scroll persistence
    // until some later navigation ends the window.
    if (plan.wholesale && !panel.searching && Menu.open)
      Menu.beginRestore(panel.currentPageId)
    // Arm the row-motion latch whenever this sync will glide rows. The
    // fit measures the RESTING height off live delegate geometry, and a
    // gliding row is not at rest: an inserted row is parented at the y it
    // is sliding away from, and a removed one is still parented at the y
    // it is sliding out of. Measuring inside that window returns the
    // layout the rows are leaving, and because the delegate count already
    // matches the model the result looks like a valid measurement and is
    // kept - which is how a three-row page keeps a six-row card. The
    // latch holds the fit for exactly the transition's own duration, the
    // same shape as Menu.slotClosing holds it for a closing slot.
    if (plan.glide) {
      panel._rowsMoving = true
      rowsMotionTimer.restart()
    } else if (panel._rowsPending) {
      // A queued install never wrote, so no rows glide for it: a latch
      // armed by the plan it supersedes (search teardown's reveal,
      // coalesced away by the rebuild behind it) must not outlive it, or
      // the landing fit measures from the model estimate while the
      // delegates it will show are already at rest.
      panel._rowsMoving = false
      rowsMotionTimer.stop()
    }
    panel._queueRows(keyed, plan, false, sameTurn)
    return true
  }

  function _reweaveOnWidth() {
    if (!Menu.open || panel.searching) return
    if (panel._seenGridCols === panel.gridCols) return
    panel._seenGridCols = panel.gridCols
    // Keyed, not wholesale. A column change is a re-weave of the
    // header/spacer slots, which the keyed sync expresses as insert,
    // remove and move, so the cursor keeps its row and the
    // repositioning glides. Forcing a bulk install here made every
    // width change a clear-and-refill: the view was emptied for a
    // tick, the cursor landed on row 0, and the remembered seat came
    // back a frame later - a visible jump to the first entry on every
    // summon and every back navigation, since both resize the card.
    // Most columns do not reach a header at all, and the candidate
    // then compares equal, which is the early return doing its job.
    panel.recomputeRows("reveal", true)
  }

  // Open-slot lookup without a full scan. The tracked uid/index names the
  // row holding expanded or info-open state -> O(1) check on every rev bump.
  // Returns -2 when the tracked uid is absent, which is the only case that
  // falls back to the full scan below.
  function _trackedOpenIdx() {
    const uid = panel._openSlotUid
    const at = panel._openSlotIdx
    if (uid === "" || at < 0 || at >= panel.rowsModel.length) return -2
    const it = panel.rowsModel[at]
    if (!it || String(it.uid) !== uid) return -2
    if (Menu.isExpanded(it) || Menu.infoOpen(it)) return at
    return -2
  }

  // Full scan for the open-slot row, preferring the last (bottom-most) match.
  // Refreshes the tracked uid/index -> the rev handler stays O(1) while the
  // open row is stable, and the answer is the one a full scan gives.
  function _scanOpenSlot() {
    let found = -1
    let uid = ""
    for (let i = 0; i < panel.rowsModel.length; i++) {
      const it = panel.rowsModel[i]
      if (it && (Menu.isExpanded(it) || Menu.infoOpen(it))) {
        found = i
        uid = String(it.uid)
      }
    }
    panel._openSlotUid = uid
    panel._openSlotIdx = found
    return found
  }

  // Row-motion latch, true while the view's add/remove-displaced glide is
  // still running. ListView does not publish an end edge for those
  // transitions, so this is a grace window matched to their source clock
  // (Ui.fastGraceMs), not a guess at readiness: the live fit verdict below
  // still gates every measurement. Gated on MotionPolicy through the token,
  // so a kill-switched shell never waits for a transition that is off.
  Timer {
    id: rowsMotionTimer

    interval: Ui.fastGraceMs
    repeat: false
    onTriggered: {
      panel._rowsMoving = false
      // The rows have come to rest, so the height they imply is finally
      // measurable. Nothing else will queue a fit on its own: the one
      // that gave up already committed. A closed surface has no resting
      // geometry to measure, and the next summon fits itself.
      if (Menu.open) panel.queueFit()
    }
  }

  Connections {
    target: root.widthAnim

    function onFinished() { panel._reweaveOnWidth() }
  }

}
