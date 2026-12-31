pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Vibranium.Common.Menu 1.0
import Vibranium.Common.Ui 1.0

// Row-set delivery policy for the menu card, split from MenuPanel along the
// row loading boundary. The panel owns every row-set fact (_records,
// _pendingGen, the quiesce fields); this object owns the delivery policy,
// the keyed write choreography and the open-slot lookup. All state writes
// target `panel`, so there is one writer per fact and no parallel store.
// The sibling MenuPanelRowInstall owns the install/queue half of the same
// pipeline.
Item {
  id: root

  required property var panel
  required property var list
  required property var grid
  required property var metrics
  required property var rowInstall

  // --- row-set delivery policy ---
  //
  // "Do these rows glide, and is this a wholesale rebuild" is ONE
  // question with two answers, asked here and nowhere else. A call site
  // states only what it knows - why the row set is being recomposed - and
  // this function adds the input only the panel can see, so no call site
  // can be silently overruled.
  //
  // Intents:
  //
  // "rebuild" - the row set is being replaced wholesale for a reason
  // that is not a row appearing or disappearing: page navigation, a
  // new bundle, search teardown, the open-time reconcile, a startup
  // preload. Wholesale install, no row motion.
  // "reveal" - rows were gained or lost in place while the user is
  // looking: a showIf commit, a guard verdict, the "/" filter, a
  // search keystroke, a column re-weave. Keyed incremental install,
  // with the add/remove transitions running unless the projection is
  // a ranked search (see rowSyncPlan).
  //
  // Any other intent is a rebuild. An unrecognised intent is the safe
  // reading, never an accidental glide.
  //
  // A wholesale install CANNOT glide, and that is a property of the
  // mechanism rather than a policy preference. The whole new set arrives
  // through one model write, so a wholesale row set is a clear and a
  // refill: the rows that leave have nothing left to animate them out,
  // and the ones that arrive have no gap that reads as "a row appeared
  // here". What a caller could ask for instead is the whole new set
  // fading in over an empty list, which is the clear-and-refill the bulk
  // path exists to perform, in slow motion, underneath a
  // beginSwap/endSwap window that assumes a masked refill.
  //
  // What silences it is the gate and not the write: syncAnimated is false
  // for every wholesale plan, and it is exactly what List.rowMotion and
  // GridList.syncAnimated read, so no add, remove or displaced transition
  // runs. The plan therefore never answers yes to both, and a caller that
  // wants a rebuild says "rebuild" and never asks for motion, so there is
  // no second answer sitting there ignored.
  function rowSyncPlan(intent, rowCount, modeRestore) {
    // Named here rather than folded into one boolean expression: a
    // projection wider than the visible list is the state that makes an
    // incremental install impossible rather than merely undesirable. The
    // row set and the installed array are in step by construction - nothing
    // outside this panel writes the model - so an incremental install is
    // refused here because the projection is too wide to show, not because
    // the model is behind.
    const srcPage = panel.installedPage
    return MenuLayout.rowSyncPlan({
      intent: intent,
      rowCount: rowCount,
      searching: panel.searching,
      scopedActive: Menu.scopedActive,
      modeRestore: modeRestore === true,
      sourceCount: !!srcPage && Array.isArray(srcPage.items) ? srcPage.items.length : 0,
      fullRows: Ui.listFullRows,
      animationsEnabled: MotionPolicy.enabled
    })
  }
  function recomputeRows(intent, sameTurn, modeRestore) {
    // Nothing to render while closed - and skipping keeps killswitch
    // closes free of four-digit row churn. Reopening re-triggers
    // through the stack/query/bundle connections.
    if (!Menu.open) return
    // Degenerate-geometry guard: before the window's configure lands,
    // grid math runs with junk column counts and would weave a throwaway
    // model (plus a full delegate rebuild when real geometry arrives).
    // onGridColsChanged re-triggers recomposition once width settles;
    // minimum card widths keep cols > 1 in every legitimate layout.
    if (panel.gridMode && panel.gridCols <= 1 && !panel.searching) return
    // The page record these rows belong to, read from the FRAME rather than from
    // Menu.page (a binding over pageId, still the outgoing page inside a change
    // handler - the same reason the branch below reads the id fresh). Published
    // as the panel's layout page here, so the width pass and the row-sync plan
    // read the page this row set belongs to instead of asking a singleton
    // mid-transition.
    panel.installedPageId = Menu.frame ? Menu.frame.id : ""
    panel.installedPage = panel.installedPageId !== "" ? Menu.pageById(panel.installedPageId) : null
    let candidate
    if (panel.searching) {
      // Sectioning (bucket per owning page, separators opening each group)
      // is a pure transform - it
      // lives in MenuLib next to search/buildIndex.
      //
      // The resolver is Menu.pageById, not a bundle-only map: an indexed
      // picker registers its rows under a dynamic page id (Menu.indexExternal
      // via injectPage), and pageById spans bundle, dynamic and option pages.
      // A bundle-only map left every such hit unresolvable, which cost the row
      // its uid as well as its type and call, and keyedRows refuses an install
      // on the first unkeyable row - so one font family or keybinding anywhere
      // in the hit set suppressed the whole result, and a query with real
      // matches read as a dead search bar.
      // The query rides along so a row that names a section the user typed
      // (the Blur link, under "blur") can lead the list instead of being
      // filed under the page it lives on, after the rows it opens.
      candidate = MenuLib.groupSearchResults(Menu.results, Menu.pageById, Menu.isVisible, Menu.query)
    } else if (panel.scopedSearching) {
      // "/" quick-filter stays on this page, but a nested match now renders
      // as a flat top-level result row - the same visual language as global
      // search - carrying the group chain its landing walks to open the real
      // nesting. A row that matched in its own right keeps its subtree.
      candidate = MenuLib.scopedResultRows(
        panel.installedPage, Menu.scopedQuery)
      if (!panel.searching && panel.gridMode)
        candidate = panel.composeGridRows(candidate)
    } else {
      // Read the target page FRESH: panel.currentPageId (a cached var
      // binding) hands back the PREVIOUS page inside change handlers,
      // which would latch restore-protection onto the wrong page and let
      // mid-swap cursor churn pollute the destination's saved state.
      const pg = panel.installedPage
      const src = pg ? pg.items : []
      // isListed, not isVisible: a blocked row keeps its slot and is drawn
      // under a mute box, so the row set only changes when the page itself is
      // rebuilt.
      candidate = src.filter(item => Menu.isListed(item))
      // Only grid pages weave section headers and row-fill spacers into the
      // flat slot list. Running this on a list page padded every labelled
      // separator out to the grid column count, so plain menus grew blank
      // spacer rows that the cursor could land on. Search results stay flat.
      if (!panel.searching && panel.gridMode)
        candidate = panel.composeGridRows(candidate)
    }

    // Giant unranked pages install the head window only: the viewport shows
    // a dozen rows and typing narrows the rest, so installing thousands is
    // open-time model churn for rows no delegate shows. The cap matches
    // listFullRows, which keeps the installed set in the wall regime (a
    // smaller cap would fully instantiate every installed delegate
    // instead). Ranked global results stay whole and grid pages keep their
    // chrome; small pages never reach this branch. The hint rides the same
    // bare separator shape groupSearchResults weaves into result sets.
    if (!panel.searching && !panel.gridMode && candidate.length > Ui.listFullRows) {
      const total = candidate.length
      candidate = candidate.slice(0, Ui.listFullRows)
      candidate.push({
        type: "separator",
        uid: "sep:cap-hint",
        label: (total - Ui.listFullRows) + " more - keep typing to narrow"
      })
    }

    const records = panel.keyedRows(candidate)
    if (records === null) {
      panel._invalidatePendingRows()
      return
    }

    const plan = panel.rowSyncPlan(intent, records.length, modeRestore)
    const prev = panel.rowsModel
    if (prev.length === candidate.length) {
      let same = true
      for (let i = 0; i < candidate.length; i++) {
        if (prev[i] !== candidate[i]) {
          same = false
          break
        }
      }
      // A rebuild is unconditional: it exists because the MODEL is out of
      // step with the row set, and a candidate that compares equal says
      // nothing about that. A reveal is a delta, so an equal candidate
      // means there is nothing to reveal.
      if (same && !plan.wholesale) return
    }

    // Publish the row set before the install. A search projection installs
    // synchronously now, and its head seat resolves selectable rows against
    // rowsModel; publishing after the install left the seat scanning the
    // outgoing set, which parked the cursor on the incoming set's leading
    // separator. The equality check above still compares against the outgoing
    // set, captured in `prev`.
    const fromH = panel._currentListH()
    panel.rowsModel = candidate
    if (!panel.syncRowsList(candidate, plan, records, sameTurn)) return
    panel.projectRows(candidate)
    // A close latch belongs to a row this model still lists. `candidate` is
    // the authoritative "what the model will show", so the reconcile needs
    // no view timing: keyed sync destroys a delegate exactly when its key
    // leaves, so anything pruned here has no delegate left to report.
    Menu.pruneSlotCloses(candidate)
    // Width first: a grid fit reads gridGeometry, which now uses widthTarget,
    // so the target must already describe THIS page's row set when the fit
    // resolves - otherwise the first frame is sized from the old page's width.
    metrics.recalcWidth()
    // Capture the visible size before publishing the new projection. A filter
    // that drops rows otherwise makes _currentListH read the NEW model by the
    // time the fit arms, so the tween sees zero distance and snaps the card.
    panel.queueFit(fromH)
  }

  // Whether this install can be sized from the MODEL: nothing open, closing,
  // moving or swapping anywhere, so every row rests at RowGeometry's height
  // and no delegate has to be read. The measured path exists to absorb an
  // open slot's live geometry; without one it defers two event-loop turns and
  // retries for a number the model already knows exactly. A ranked search
  // projection is the shape this matters most for: it never renders a slot,
  // and it re-installs on every keystroke.
  // Whether any installed row is open, closing or holding its description.
  // The resting-fit shortcut and the retry probe both have to answer this,
  // and they have to answer it the same way: a row one of them counts as
  // resting and the other does not is a card sized from a delegate the other
  // is still waiting for. Model-level, so it covers rows no delegate shows.
  function _anyRowOpen(rows) {
    const pool = Array.isArray(rows) ? rows : []
    for (let i = 0; i < pool.length; i++) {
      const it = pool[i]
      if (it && (Menu.isExpanded(it) || Menu.infoOpen(it) || Menu.isSlotClosing(it)))
        return true
    }
    return false
  }

  function _restFitReady() {
    if (panel.expansionNeedH > 0) return false
    if (Menu.slotClosing || panel._rowsMoving || list.inSwap) return false
    if (panel._anyRowOpen(panel.rowsModel)) return false
    if (panel._anyRowMoving()) return false
    return true
  }

  // Whether any live row delegate is still opening, closing or moving its
  // slot. Those fields live on the delegates only, so the model cannot answer
  // this and the resting-fit shortcut and the retry probe must ask the same
  // question.
  function _anyRowMoving() {
    const kids = list.contentItem ? list.contentItem.children : []
    for (let i = 0; i < kids.length; i++) {
      const d = kids[i]
      if (!(d instanceof Entry)) continue
      if (d.slotMotionMs > 0 || d.descSlotH > 0 || d.expandSlotH > 0) return true
    }
    return false
  }

  // The model height is final: publish it without waiting for delegates.
  // The latch is left to _resolveFit, which arms the height before publishing
  // it; a write here would invalidate the region binding a turn early.
  function _fitModelFromPending() {
    panel._fitPending = false
    panel._resolveFit(-1, panel._fitGen, panel._fitTransGen)
  }
  function _tryFit() {
    if (!panel._fitPending || !panel._fitSettled) return
    const rows = panel.rowsModel || []
    if (panel.gridMode || rows.length === 0 || panel._rowsMoving
      || !panel._anyRowOpen(rows)) {
      // The resting height cannot be measured yet, but the card does not
      // have to wait for the slide to finish before following it: the model
      // knows how tall the row set is and reads no delegate geometry.
      panel._fitModelFromPending()
      return
    }
    const fit = list.fitHeight(panel.availListH, Math.min(10, rows.length))
    // A fit that cannot be measured sizes the card from the model (see
    // _resolveFit). A later edge that makes the delegates measurable queues
    // a new fit and corrects it; nothing waits on a budget here.
    if (fit < 0) {
      panel._fitModelFromPending()
      return
    }
    panel._fitPending = false
    panel._resolveFit(fit, panel._fitGen, panel._fitTransGen)
  }

  function queueFit(fromH) {
    const rows = panel.rowsModel || []
    // A summon installs its grid rows a turn after the open edge. Fitting the
    // empty set first drops the card to chrome height for one frame; the
    // install's own fit immediately below is the one that matters.
    if (panel.gridMode && rows.length === 0 && !panel.shown) return
    if (panel._fitPending) {
      panel._tryFit()
      return
    }
    panel._fitFromH = fromH !== undefined ? fromH : -1
    const fitGen = ++panel._fitGen
    panel._fitTransGen = panel._transitionGen
    if (panel.gridMode || rows.length === 0) {
      panel._fitPending = false
      panel._resolveFit(-1, fitGen, panel._fitTransGen)
      return
    }
    // Without motion the measured fit cannot be absorbed, so it is not run:
    // its two event-loop turns would each be a real frame and the card would
    // show the row build before snapping to the measurement. The model height
    // is a measurement of its own (rowRestHeight drives real Text probes), so
    // it is final here.
    if (!MotionPolicy.enabled) {
      panel._fitPending = false
      panel._resolveFit(
        panel.snappedListH(panel.availListH, Math.min(10, rows.length)),
        fitGen, panel._fitTransGen)
      return
    }
    // A fit queued while a slot is open cannot reach _fitSettled: the slot
    // keeps expansionNeedH above zero until it closes, which is exactly the
    // state a result landing or a mode restore installs into. The model's
    // resting height is final and the slot's growth is carried by the region,
    // so commit from the model now instead of leaving a fit pending forever.
    if (panel._restFitReady() || (!panel._transitionActive && panel._anyRowOpen(rows))) {
      panel._fitModelFromPending()
      return
    }
    panel._fitPending = true
    panel._tryFit()
  }

  // The rows' own height, with no delegate read. Final - not an estimate - for
  // a card too young to have anything open on it, and that is the whole
  // condition queueFit's measurement turns wait on, so a caller that knows it
  // holds can commit the height now instead of three frames from now.
  function fitFromModel() {
    panel._fitGen++
    panel._fitPending = false
    panel._resolveFit(-1, panel._fitGen, panel._transitionGen)
  }
  function keySeq(rows) {
    // Memoized on the array identity -> one fold per distinct instance.
    if (rows === panel._keySeqSrc) return panel._keySeqVal
    const seq = MenuLib.rowKeySeq(rows)
    panel._keySeqSrc = rows
    panel._keySeqVal = seq
    return seq
  }

  // The row set this panel's own guard accepts, and the records the views
  // show. The guard keeps the keyed-model validate vocabulary: four rows
  // in, four rows out is not an install the height table can absorb when
  // two share one identity (List refuses both, prunes both, raises an
  // identityError nobody reports), so the codes name the refusals this
  // panel can still make. What the array took away is the report on
  // everything else: nothing names a plan that could not be applied, a
  // payload that is not an object, or a state the model drifted into,
  // because a single array assignment it cannot be asked to violate has no
  // such states.
  //
  // Why the refusal has to stay: two live rows on one identity is the one
  // failure List.qml cannot absorb. It refuses to measure either of them,
  // prunes both from the table and raises identityError - and that
  // property is reported by nobody, by design (List.identityError), so a
  // duplicate that reached the model would degrade the height table with
  // nothing anywhere saying why. Measured: three rows in, three out, both
  // duplicates rendered, identityError "duplicate_identity", the table
  // left holding only the row that had the identity to itself.
  //
  // The array is fresh, holding the caller's own row objects. A fresh
  // array is what makes an install observable at all: assigning the array
  // the model already holds would not notify, and a rebuild whose candidate
  // is element-wise identical to the row set already installed - the same
  // objects, the same order, which recomputeRows installs rather than
  // dropping - is exactly that case.
  function keyedRows(candidate) {
    const guarded = MenuLib.rowSetGuard(candidate)
    return guarded.rows
  }

  // The array assignment is the model's single write: the views read
  // panel._records directly, so there is no result to inspect and no second
  // verb to fall back from: the write lands, or the array handed to it was
  // not one - and keyedRows above has already answered the only question
  // this panel's rows can get wrong.
  //
  // `keepRow` says whether the cursor should stay on the ROW it was on
  // across the write. The view is the only thing that knows a row by
  // identity and the only thing that knows a change is coming, so it is
  // the one that can put the cursor back - but only a caller that wants
  // the cursor to stay may ask for it. A caller that seats the cursor
  // itself (the search projections, which seat the head of the new order)
  // must not: the keep answers a model change by restoring the row the
  // cursor was on, and a projection that keeps that row at the same index
  // moves no index at all, so the keep would outlive the change it was
  // armed for - holding the bar at a width the card has already left, and
  // swallowing the first cursor move the user makes afterwards.
  // Where the cursor belongs in `next`, given where it was in the CURRENT row
  // set (panel._records). The row is named by its uid in the payload this panel
  // owns, never by asking the view: the view still holds the row set being
  // replaced, so an identity lookup through it answers with the row that
  // inherited the old index - in a menu, a separator. When that row is gone (a
  // Delete on the row under the cursor) the answer is the nearest row that can
  // hold a cursor: forward from the old index, else backward, so the cursor
  // never parks on a separator or on the Add row. rowsModel already holds the
  // set that is landing, which is what the selectable test must answer for.
  // -1 means there is no row to put it on.
  function cursorIndexAfter(fromIndex, next) {
    return MenuRows.cursorIndexAfter(panel._records, fromIndex, next,
      (i) => panel.isSelectableIndex(i))
  }

  function _writeRecords(records, keepRow) {
    // A cleared search restores the row saved at entry, not the result row
    // the cursor is on now. Arm that row by identity at the model's single
    // write site, so both install shapes (keyed and wholesale) hand the same
    // target to the view before it replaces the row set. The view restores
    // it from the page rows it is adopting: no seat against the outgoing
    // one-row projection, and no second correction once the page lands.
    const armSavedRow = !panel.searching && !panel.scopedSearching && !panel.gridMode
      && !panel._searchClearByResult && panel._searchReturnIdx >= 0
      && panel._searchReturnUid !== ""
      && panel._searchReturnPage === (Menu.frame ? Menu.frame.id : "")
    if (armSavedRow)
      list.keepRow(panel._searchReturnUid, panel._searchReturnY, panel._modelListH())
    // An install that changes the row COUNT is a live row edit, not a
    // re-order: a row was added or removed under the cursor while the cursor
    // stayed on the row the user was looking at. Two answers follow, and this
    // is the only place that holds the row set the view is leaving AND the one
    // it is about to read.
    //
    // 1. The cursor's ROW keeps its place at a new index, resolved in the
    // payload: a lookup in the view answers with whatever row inherited the
    // old index (in a menu, a separator), because the view still holds the
    // previous row set. reseatAfter applies the index once the count has
    // moved (see List.onCountChanged).
    // 2. The bar is put where the row is in the same frame instead of gliding
    // across the gap the edit opened - a glide from the row's old y to its
    // new one is a bar covering the bottom of the row above and the top of
    // the row below. Re-orders (equal counts) keep the ordinary glide.
    const countEdit = panel._records !== null && panel._records.length !== records.length
    // A projection seats its own head (see _installRows and seatFilteredHead),
    // so it must not arm the identity restore: the arm is consumed by the
    // count change the head seat races, and applying it afterwards puts the
    // cursor back on the row it held before the query at whatever index that
    // row now has - the last row of a narrowed projection, not the head.
    if (countEdit && keepRow !== false) {
      list.snapHighlight()
      list.reseatAfter(panel.cursorIndexAfter(list.currentIndex, records))
    }
    // The model is about to change, and a model change moves the cursor off
    // the row it was on. The view puts it back on that row - the view is the
    // only thing that knows a row by identity, and this is the only thing
    // that knows a change is coming. A count edit is the exception: the
    // destination above already names the row, and arming the identity
    // restore as well would spend the arm on the stale lookup this avoids.
    if (keepRow !== false && !countEdit) list.keepCursor()
    else if (keepRow !== false) list.pinHighlight()
    panel._records = records
    // The saved-row target is resolved against the row set the view is
    // adopting. Apply that set in this turn so the first frame after the
    // erase already carries the target row instead of the empty projection.
    if (armSavedRow) {
      list.forceLayout()
      list.restoreKeptRow()
    }
    // A model replacement ends user-motion provenance: any cursor move
    // after this point is the view adjusting, not the user asking, until
    // the next seat. Without this, a native adjustment landing on some
    // row would be persisted by track as a remembered seat.
    list.noteModelWrite()
    // The identity epoch, advanced here and nowhere else: this is the
    // model's one write, so it is the only place a new key sequence can
    // appear.
    const seq = panel.keySeq(records)
    if (seq !== panel._lastSeq) {
      panel._lastSeq = seq
      panel._epoch++
    }
  }
  function _quiesceLoad() {
    return {
      armed: panel._quiesceArmed,
      events: panel._quiesceEvents,
      seen: panel._quiesceSeen,
      armedAt: panel._quiesceArmedAt
    }
  }

  function _quiesceStore(state) {
    panel._quiesceArmed = state.armed
    panel._quiesceEvents = state.events
    panel._quiesceSeen = state.seen
    panel._quiesceArmedAt = state.armedAt
  }

  function _quiesceDisarm() {
    panel._quiesceStore(MenuQuiesce.idle())
  }

  function _quiesceArm() {
    panel._quiesceStore(MenuQuiesce.armed(Date.now()))
  }

  // True when a motionless install may write: nothing outstanding, the
  // outstanding write quiesced (no new structural churn since the last
  // check), or the wait ran out. Callers re-queue through the normal
  // coalescing when held, so the latest wins and nothing freezes.
  function _quiesceReady() {
    const verdict = MenuQuiesce.check(panel._quiesceLoad(), Date.now(),
      panel._quiesceWaitMs)
    panel._quiesceStore(verdict.state)
    return verdict.ready
  }

  function _releaseSwap() {
    if (panel._swapping) {
      panel._swapGen++
      list.endSwap()
      panel._swapping = false
    }
    panel._swapPendingGen = -1
  }

  // True when the candidate holds the very same row objects, in order, as
  // the installed model. Same uids alone are not enough to skip: a fresh
  // container rebuild mints new objects (payloads refreshed), and only the
  // model write hands those to the delegates. Same references mean there
  // is literally nothing to publish - and reassigning the array anyway
  // resets the native view, whose cursor adjustment paints one wrong frame
  // (the Help tail) with the highlight gliding there and back.
  function _sameRecords(records) {
    return MenuRows.sameRecords(panel._records, records)
  }

  function _invalidatePendingRows() {
    panel._pendingGen++
    panel._pendingCandidate = null
    panel._pendingPlan = null
    panel._releaseSwap()
  }

  // Clear the cursor ahead of a model write while a summon is settling.
  // Whatever the view holds - a stale tail index, a rebind-seated head, a
  // native clamp - is gone a turn later, and the index diff carries
  // whatever is under the cursor across the swap (clamping a stale row to
  // the new tail: the Help-first frame). A cleared cursor survives the
  // diff untouched, so every frame until the landing seat is empty rather
  // than wrong. Outside a summon this is a no-op by contract: callers only
  // invoke it on the install paths below while _summonSeat is armed.
  function _clearCursorForSwap(records) {
    // A search exit replaces the hit projection with the page and restores
    // the row saved at entry. The hit's index names nothing in the outgoing
    // projection once the page is armed, and the view would paint it under
    // the bar until the page rows land. Clear it for the swap, exactly as a
    // summon does: an empty frame until the saved row is restored is the
    // correct answer, and the identity target fills it on the model edge.
    const savedReturn = !panel.gridMode && panel._searchReturnPending
      && !panel._searchClearByResult && panel._searchReturnUid !== ""
      && panel._searchReturnPage === (Menu.frame ? Menu.frame.id : "")
    if (!panel._summonSeat && !savedReturn) return
    if (panel.gridMode) {
      if (grid.currentIndex !== -1) grid.currentIndex = -1
      return
    }
    // A cursor whose ROW the incoming set still lists crosses the write
    // instead of being cleared for it: _writeRecords arms the identity
    // restore (hence keepCursor/PinHighlight), the bar holds the row's
    // geometry, and the landing seat finds the cursor already where it was.
    // Clearing it in this case made the first open of a page drop its
    // selection bar - and the row under it - for one frame every time:
    // the install cleared a cursor it then put back on the very same row.
    if (panel._summonSeat && panel._cursorSurvives(records)) return
    list.releaseHighlightHold()
    if (list.currentIndex !== -1) list.seat(-1, "land", true)
  }

  // Whether the row under the cursor is still in `records`. Looked up by uid
  // in the payload, never in the view: the view has not adopted the new set
  // yet, so a lookup there answers with whatever row inherited the index.
  function _cursorSurvives(records) {
    return MenuRows.cursorSurvives(panel._records, list.currentIndex, records)
  }

  Connections {
    target: root.list

    // A failed measurement can recover on an edge that leaves _fitSettled
    // true (a delegate finally lays out, a count heals, a swap releases).
    function onCountChanged() { root.panel._tryFit() }
    function onContentHeightChanged() { root.panel._tryFit() }
    function on_InSwapChanged() { root.panel._tryFit() }
  }

  Connections {
    target: root.list.contentItem
    function onChildrenChanged() {
      if (root.panel._quiesceArmed)
        root.panel._quiesceStore(MenuQuiesce.note(root.panel._quiesceLoad()))
    }
  }

}
