pragma ComponentBehavior: Bound
// qmllint disable signal-handler-parameters
import QtQuick
import Quickshell
import qs.common
import qs.features.clipboard
import qs.features.powerMenu
import "../../common/ui/PanelKeys.js" as PanelKeys
import "../../common/ui/SlotGrowth.js" as SlotGrowth
import "../../common/ui/KeyHint.js" as KeyHint

// Power menu card - declarative via PanelCard + PanelFocus.
// Filtering is simple substring AND over label/sub/desc.
PanelCard {
  id: panel

  maxHeight: 600
  hardMaxHeight: 1200
  outerPad: Ui.outerPad
  filterH: Ui.filterH
  listTopGap: Ui.listTopGap
  emptyMinH: Ui.emptyMinH
  baseWidth: 360
  rowIconW: 26
  _maxLabelW: 400
  count: list.count
  contentHeight: list.contentHeight
  rows: panel._rows
  // The gap between rows is the LIST's, read rather than assumed: the card
  // sums the same gap the list places, so the region's bottom edge stays on
  // a row boundary whatever a surface decides to space its rows by.
  rowSpacing: list.spacing
  exactListH: count > 0 ? list.fitHeight(panel.availListH) : -1
  // The list owns the growth claim (List.revealNeedH) and the rule that turns
  // it into a region lives once, in SlotGrowth.js - the same one the menu,
  // the launcher and the password manager use, so a staged confirm under an
  // action row cannot be sized by a different geometry than a dropdown
  // anywhere else in the shell.
  //
  // `slotOpen` is separate from the region override because a slot that fits
  // in the resting region asks for no resize while still making the content
  // taller; see PanelCard._latchRestingBuffer. It reads the claim, which is
  // the rule every card keeps, and no slot is open across a filter's rebuild
  // on this panel: a destructive row leaves the filter behind before its
  // dropdown is armed (see activateCurrent), so the restore the user watches
  // is the card's own size tween and not a slot's geometry standing in for it.
  slotOpen: list.revealNeedH > 0
  slotRegionH: SlotGrowth.regionForSlot(
    list, panel.restingListH, panel.screenMaxListH)
  // A keystroke is a real resize, so the card glides to its fitted height
  // even inside the show gate - the launcher carve-out, same rule: without
  // this a filter typed before the appear animation finishes snaps.
  sizeMotionDuringGate: panel.searching
  // The fault box is all that is card-level now: the confirm stage is a row
  // slot, so it grows the list's own region instead of the card's reserve.
  bottomReserve: panel.reserveH

  readonly property bool searching: PowerMenu.query !== ""
  readonly property var _rows: PowerMenu.results

  // The staged confirm under one destructive row. One action at a time, and
  // the ACTION is the service's (PowerMenu.confirmationAction - the only thing
  // confirmPending will run), while the row and the stage live in the shared
  // state machine, exactly as they do for the clipboard and launcher rows.
  // So the question opens under the action that asked for it and the list
  // grows for it; the card reserves nothing below the list.
  ConfirmStage { id: confirmStage }
  readonly property bool armed: confirmStage.armed
  // Open OR still folding shut. The two are not the same span on purpose:
  // the state's key ends at the cancel, the list claim ends when the slot is
  // flat (see closeConfirm), and anything that must not read a slot-inflated
  // geometry - the height table's guard, the highlight bar - spans both.
  readonly property bool slotInFlight: panel.armed || list.autoRevealIndex >= 0

  // One box for both faults: a config fault names the file state, a dispatch
  // fault names the verdict Session returned. Both clear on the next arm.
  readonly property string faultMessage: PowerMenu.configFaultMessage !== ""
    ? PowerMenu.configFaultMessage
    : (panel._faultText[PowerMenu.dispatchFault] ?? "")
  readonly property var _faultText: ({
    confirmation_required: "Session needs an on-screen confirmation for that action",
    unknown_action: "Session did not run that action",
    busy: "A session action is already running",
    failed: "The session action could not start",
    confirmation_unavailable: "Session exposes no confirmation gate",
    dispatch_error: "The confirmation could not be delivered",
    nothing_to_confirm: "Nothing to confirm"
  })
  readonly property real reserveH: faultNotice.height > 0 ? faultNotice.height + Ui.s : 0

  readonly property bool primarySurface: visible
  property int _swapGen: 0
  // Coalescing latch for the re-entrant onResultsChanged loop: the handler
  // calls syncRows(), which reads PowerMenu.results in a callLater; a
  // follow-up publish can land before that turn drains and fire the handler
  // again. One pending swap absorbs both publishes instead of queuing two
  // swaps for the same result set.
  property bool _rowsPending: false
  // The record array the model shows. syncRows is its only writer and the
  // ScriptModel below reads it through `values`, so this is the model's whole
  // data path - and it holds the same record objects a filter returns, never
  // copies of them, which is what keeps a payload comparison by identity from
  // calling every keystroke a change.
  property var _records: []
  // Keyed action rows. Keys are the action id (stable across filtering,
  // which returns the same record objects), so a query change diffs
  // incrementally instead of resetting the view and losing the bar.
  ScriptModel {
    id: actionModel
    values: panel._records
    // `id` is the identity the height table already keys on and the one this
    // panel already treats as a row key, so the model's own identity field
    // and List's rowIdentity name the same thing. The records reach the
    // delegate whole, as modelData - there is no wrapper role to unwrap.
    objectProp: "id"
    // Payloads compare by identity, as they did under the keyed model: a
    // record mutated in place after a sync was invisible there, and the
    // default (Structure) would compare by content and re-emit it.
    comparisonMode: ObjectComparison.Identity
  }
  // Identity epoch for List's height table. A ScriptModel reports neither a
  // revision nor a key-set flag, so the panel owns the counter: the key
  // sequence is folded into _keySeq, and every sequence that differs from the
  // last one advances the epoch. A fingerprint alone would not do - List.qml
  // wants the revision monotone, and reordering back to an earlier sequence
  // repeats a fingerprint. Driven from a handler rather than from a binding,
  // because a binding that writes the value it reads is a loop and the engine
  // reports one on every pass.
  property int identityRevision: 0
  property var _keySeq: ""
  Connections {
    target: actionModel
    function onValuesChanged() {
      const seq = panel.keySeq(panel._records)
      if (seq === panel._keySeq) return
      panel._keySeq = seq
      panel.identityRevision = panel.identityRevision + 1
    }
  }
  function keySeq(rows) {
    const pool = Array.isArray(rows) ? rows : []
    let seq = ""
    for (let i = 0; i < pool.length; i++) {
      const rec = pool[i]
      // A space separates the keys, and PowerMenu normalizes every id at
      // load (whitespace runs -> '-'), so no id can hold one: the separator
      // cannot forge a boundary between two rows' keys.
      if (i > 0) seq += " "
      seq += String(rec && rec.id !== undefined ? rec.id : "")
    }
    return seq
  }
  // The one refusal the keyed model's validate does not make. ScriptModel
  // accepts a duplicate id - four rows in, four rows out, no error - so this
  // stays here: two config entries that normalize to the same id would
  // otherwise put two live rows on one identity, and all List can do with
  // that is refuse to measure either of them.
  function keyedRows(source) {
    const pool = Array.isArray(source) ? source : []
    const rows = new Array(pool.length)
    const seen = {}
    for (let i = 0; i < pool.length; i++) {
      const rec = pool[i]
      const key = String(rec && rec.id !== undefined ? rec.id : "")
      if (key === "" || seen[key] !== undefined) return null
      seen[key] = true
      rows[i] = rec
    }
    return rows
  }

  Component.onCompleted: {
    PowerMenu._attachPanel(panel)
    panel.syncRows()
  }
  Component.onDestruction: PowerMenu._detachPanel(panel)

  Connections {
    target: PowerMenu
    function onResultsChanged() {
      panel.closeConfirm()
      panel.syncRows()
      if (!panel.searching) panel.recalcWidth()
    }
    function onVisibleChanged() {
      if (!PowerMenu.visible) {
        focusCtrl.mode = "list"
        landTimer.stop()
        panel._pendingActivate = null
        panel._pendingActivateKey = ""
        return
      }
      panel.show()
      list.settle(0, true)
      focusCtrl.grabList()
    }
    // The service disarms wherever it owns the stage - a config reload, the
    // surface closing, the confirm path - so the row's dropdown follows the
    // action it names rather than outliving it.
    function onConfirmationArmedChanged() {
      if (!PowerMenu.confirmationArmed) panel.closeConfirm()
    }
  }

  function syncRows() {
    if (panel._rowsPending) return
    panel._rowsPending = true
    Qt.callLater(() => {
      panel._rowsPending = false
      panel._swapGen++
      const g = panel._swapGen
      list.swapRun(g, v => v === panel._swapGen, () => {
        const rows = panel.keyedRows(panel._rows)
        // One write with nothing behind it. `values` is the only write a
        // ScriptModel has and it cannot be mutated from outside, so the
        // repair pass the keyed model needed - a refusal returned as a result
        // code, then a deliberate full replace - has no counterpart to run. A
        // refused set still writes nothing at all, exactly as it did when
        // both writes were skipped: the previous rows stay on screen until a
        // set that passes arrives.
        if (rows !== null) panel._records = rows
        // A held activation is a row of the set that just installed, so it
        // takes the seat the head-row default would otherwise take.
        if (!panel.landPendingActivate()) list.settle(0, true)
      })
      // The focus claim rides the same generation as the swap it follows: a
      // newer publish that superseded g owns the focus now, so this older
      // callLater retires instead of stealing it back.
      Qt.callLater(() => {
        if (g !== panel._swapGen) return
        panel.reassertFocus()
      })
    })
  }
  function reassertFocus() { focusCtrl.reassert() }

  PanelFocus {
    id: focusCtrl
    searchField: searchField
    serviceVisible: PowerMenu.visible
  }
  readonly property alias input: searchField.input
  property alias mode: focusCtrl.mode
  function grabList() { focusCtrl.grabList() }
  function grabFilter() { focusCtrl.grabFilter() }

  function currentRow() { return list.currentItem }
  // The stable confirm key for the row at an index: its action id (the
  // identity objectProp, keyedRows and rowIdentity all name) as a
  // string, "" when the index names no record. ConfirmStage refuses
  // "" keys, so an out-of-range seat can neither arm nor advance.
  function _confirmKeyAt(idx) {
    if (idx < 0 || idx >= panel._records.length) return ""
    const rec = panel._records[idx]
    if (!rec || rec.id === undefined || rec.id === null) return ""
    return String(rec.id)
  }
  function moveSelection(dir) {
    if (!list.move(dir)) return
    // Leaving the armed row closes its dropdown, by stable id: landing
    // on a different action closes the armed row's confirm even if a
    // resort kept it at the same index.
    if (panel.armed && confirmStage.key !== panel._confirmKeyAt(list.currentIndex)) panel.closeConfirm()
  }
  // Open the staged confirm for the action `key` (its stable id).
  // Arming is what the activation did: the service holds the action
  // name, this holds the id it went with, and the reveal claim seats
  // by the index that id occupies now.
  function armConfirm(key) {
    if (key === "") return
    confirmStage.arm(key)
    const idx = panel.indexOfAction(key)
    if (idx >= 0) list.autoRevealIndex = idx
  }
  // One stage per activation: each Enter on the row advances it, so the
  // hint and the armed state cannot be reached by two different rules.
  // The pointer edge calls this same body: the armed slot emits its
  // row's id, advance refuses ("ignored") any id but the open one, and
  // only "confirmed" runs the pending action.
  function confirmByKey(key) {
    if (confirmStage.advance(key) === "confirmed") PowerMenu.confirmPending()
  }
  function closeConfirm() {
    if (!confirmStage.open && !PowerMenu.confirmationArmed) return
    confirmStage.close()
    PowerMenu.cancelPending()
    // The list's claim is NOT released here, and that is the whole of the
    // "collapsing the dropdown grows the window and leaves a gap under the
    // list" defect. `autoRevealIndex` IS the card's `slotOpen`, so clearing it
    // at the START of the collapse tells the card no slot is open one turn
    // before the row is actually flat - and `_latchRestingBuffer` takes its
    // next sample right then, latching the inflated contentHeight as the
    // RESTING size. It only re-latches on a row-set change, so the card stayed
    // 60px too tall with the collapsed dropdown's gap still in it, across
    // reopens.
    //
    // Measured on this panel with the claim released at the collapse (row 4 of
    // 6, a 62px slot):
    //   open     contentHeight 354  restingBufH 0     region 292  card 364
    //   +1 turn  row still 87px     restingBufH 354   region 354  card 426
    //   settled  contentHeight 292  restingBufH 354   region 354  card 426
    //
    // So the claim is released by the row that owns it, on the slot's own
    // terminal edge (releaseReveal), which is also after any destruction that
    // takes the row with it. Until then the claim keeps `slotOpen` true, which
    // keeps both resting latches gated - that is what they are gated FOR.
  }
  // Released by the row whose slot held the claim, once that slot has finished
  // collapsing (DropdownSlot.closeFinished) or is being destroyed. Guarded on
  // the claim itself, so a row still folding shut cannot release a claim a
  // later arming has already taken for another row.
  function releaseReveal(idx) {
    if (list.autoRevealIndex !== idx) return
    list.autoRevealIndex = -1
  }
  function activateCurrent() {
    // A landing already in flight owns the activation: the query is cleared and
    // its row is held for the rebuild, so a second press in that window must
    // not read the restored list's head row instead.
    if (panel._pendingActivate !== null) return
    const idx = list.currentIndex
    if (idx < 0 || idx >= panel._rows.length) { list.settle(0, true); return }
    // An armed dropdown is modal for its own row: the next activation on it
    // arms the second stage, the one after that confirms. Any other row
    // answers nothing - its own activation routes instead. Both tests
    // are by the row's stable action id, the same key the pointer edge
    // emits, so keyboard and pointer advance the one machine.
    if (panel.armed && confirmStage.isArmed(panel._confirmKeyAt(idx))) { panel.confirmByKey(panel._confirmKeyAt(idx)); return }
    panel.closeConfirm()
    const it = panel._rows[idx]
    // A destructive row hit through the filter leaves the filter behind first,
    // exactly as a menu leaves search for the hit it runs: the bar clears, the
    // whole action set comes back with the card's own resize tween, and only
    // then is that row's dropdown armed on it. Arming inside the filtered list
    // kept an open slot across the filter's rebuild, where the card can only
    // restore itself with a dropdown's height folded into the geometry.
    if (panel.searching && PowerMenu.isDestructive(String(it.action ?? ""))) {
      // Held by key, not by reference: the install that rebuilds the row set
      // lands it, and the card's own resize arms it (see landPendingActivate
      // and armPendingActivate).
      panel._pendingActivate = it
      panel._pendingActivateKey = String(it.id ?? "")
      PowerMenu.clearQuery()
      focusCtrl.grabList()
      return
    }
    PowerMenu.activate(it)
    // A destructive row arms the service's stage instead of dispatching, and
    // the dropdown is that stage seen on the row that asked for it. Reading
    // the armed flag rather than testing destructiveness here keeps the
    // one rule in the service, where the allowlist lives.
    if (PowerMenu.confirmationArmed) panel.armConfirm(String(it.id ?? ""))
  }
  // A destructive row taken out of a filter: the record and its key are held
  // across the clear, because the row set that names the row is rebuilt after
  // it (see landPendingActivate, which the install calls).
  property var _pendingActivate: null
  property string _pendingActivateKey: ""
  // Q12: the card exposes no "resize finished" signal, but the two numbers
  // that define that edge are public: PanelCard.height is eased by its own
  // `Behavior on height` Glide toward PanelCard.cardHeight (PanelCard.qml:
  // 459-460, 580-596). Agreement between them IS the settle edge. Arming
  // inside that tween replaces the re-expand the user is watching with a snap
  // - the early-arm defect measured at closeConfirm above.
  readonly property bool cardSettled: Math.abs(panel.height - panel.cardHeight) < 0.5
  // Watch the live height, not a guessed duration. Every tick asks the derived
  // predicate; only the edge that lands on the target releases the held row.
  onHeightChanged: {
    if (panel.cardSettled && panel._pendingActivateKey !== "") panel.armPendingActivate()
  }
  // Bounded fallback for a card that never produces a settle edge - e.g. its
  // height Behavior stands down mid-tween because a slot override arrived, or
  // the motion policy flips, leaving height short of cardHeight with no
  // further edge. The normal release is the live edge above; this only
  // caps the no-edge case. One tick, never a spin.
  Timer {
    id: landTimer
    interval: Ui.resizeMs + Ui.fastMs
    repeat: false
    onTriggered: panel.armPendingActivate()
  }
  function indexOfAction(key) {
    const recs = panel._records
    for (let i = 0; i < recs.length; i++) {
      const rec = recs[i]
      if (String(rec && rec.id !== undefined ? rec.id : "") === key) return i
    }
    return -1
  }
  // Called by the install, BEFORE its head-row seat: the held activation is a
  // row of the set that just installed, so the cursor lands on it and the head
  // row never becomes the selection. Answered by key, not by object identity -
  // the id is this panel's identity for a row (keyedRows, List.rowIdentity).
  function landPendingActivate() {
    const key = panel._pendingActivateKey
    if (key === "") return false
    const idx = panel.indexOfAction(key)
    if (idx < 0) {
      panel._pendingActivate = null
      panel._pendingActivateKey = ""
      return false
    }
    list.settle(idx, true)
    // If the card has no resize to make - motion disabled, or the restored
    // row set came back at the same height - the predicate already holds and
    // no height edge can arrive. Arm now; otherwise the onHeightChanged edge
    // releases it, with the timer above as the capped no-edge fallback.
    if (panel.cardSettled) {
      panel.armPendingActivate()
      return true
    }
    landTimer.restart()
    return true
  }
  function armPendingActivate() {
    const it = panel._pendingActivate
    panel._pendingActivate = null
    panel._pendingActivateKey = ""
    landTimer.stop()
    // Guards are read here, at release time, not when the wait was armed:
    // the surface can close or a confirm slot can open while the card
    // resizes, and a held activation must not fire into a view that is no
    // longer there or over a slot that owns the card's geometry.
    if (!it || !PowerMenu.visible || panel.slotOpen) return
    const idx = panel.indexOfAction(String(it.id ?? ""))
    if (idx < 0) return
    PowerMenu.activate(it)
    if (PowerMenu.confirmationArmed) panel.armConfirm(String(it.id ?? ""))
  }
  function escapeChain() {
    if (panel.armed) { panel.closeConfirm(); return }
    if (focusCtrl.mode === "filter") {
      if (PowerMenu.query !== "") { PowerMenu.clearQuery(); return }
      focusCtrl.grabList(); return
    }
    if (PowerMenu.query !== "") { PowerMenu.clearQuery(); return }
    PowerMenu.close()
  }
  function jumpEnd(last) { list.jumpEnd(last) }

  function handleKey(event) {
    const k = event.key
    const ctrl = event.modifiers & Qt.ControlModifier
    // Ctrl-V pastes the clipboard into the filter from the list and takes the
    // caret, so the next keystroke extends the pasted query.
    if (PanelKeys.pasteRoute(k, event.modifiers, Qt)) {
      if (searchField.pasteText(Clipboard.history)) focusCtrl.grabFilter()
      event.accepted = true
      return
    }
    if (k === Qt.Key_F && ctrl) { focusCtrl.grabFilter(); event.accepted = true; return }
    // Delete shares Backspace's "back" meaning here, but it is not in the
    // shared table (other panels spend it on staging a delete), so it stays
    // a local key with the same list-focus guard.
    if (k === Qt.Key_Delete && focusCtrl.mode === "list") {
      focusCtrl.grabFilter(); event.accepted = true; return
    }
    switch (PanelKeys.route(k, Qt, focusCtrl.mode === "list", searchField.focused,
      PanelKeys.dropdownOpen(confirmStage.open, panel.currentRow()), false)) {
      case "swallow": event.accepted = true; return
      case "next": panel.moveSelection(1); event.accepted = true; return
      case "prev": panel.moveSelection(-1); event.accepted = true; return
      case "first": panel.jumpEnd(false); event.accepted = true; return
      case "last": panel.jumpEnd(true); event.accepted = true; return
      case "escape": panel.escapeChain(); event.accepted = true; return
      case "activate": panel.activateCurrent(); event.accepted = true; return
      case "back":
        if (focusCtrl.mode === "list") { focusCtrl.grabFilter(); event.accepted = true; return }
        break
    }
    if (PanelKeys.printable(event.text, event.modifiers, Qt)) {
      if (focusCtrl.mode === "list") {
        PowerMenu.submit(event.text)
        focusCtrl.grabFilter()
        event.accepted = true
      }
    }
  }
  Keys.onPressed: event => panel.handleKey(event)

  Item {
    id: filterBar
    anchors.top: parent.top
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: panel.outerPad
    anchors.rightMargin: panel.outerPad
    anchors.topMargin: panel.outerPad
    height: panel.filterH
    InputField {
      id: searchField
      anchors.fill: parent
      // The service owns the query; this is the one guarded bridge into the
      // control, and edited() is the only way back to the source.
      value: PowerMenu.query
      implicitHeight: panel.filterH
      placeholder: "Filter power actions..."
      inputRole: "filter"
      filterIconAlways: true
      clearable: false
      onEdited: text => PowerMenu.submit(text)

      onAccepted: panel.activateCurrent()
      onEscaped: panel.escapeChain()
    }
  }

  Item {
    id: listBox
    anchors.top: filterBar.bottom
    anchors.topMargin: panel.listTopGap
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.leftMargin: panel.outerPad
    anchors.rightMargin: panel.outerPad
    height: panel.listRegionH
    List {
      id: list
      anchors.fill: parent
      // Bound once: the model object is the single data path, and a filter
      // change writes only its `values`, so the diff happens inside the model
      // instead of handing the view a new one - the view keeps its state.
      model: actionModel
      // Center-lock scrolloff, as every other List surface has it: keyboard
      // steps keep the cursor riding the viewport middle while scrolling is
      // possible, and the seat eases under the animation gate. This list
      // was the one surface that never opted in, so it kept List's default
      // `smoothScroll: false` - a scaled display makes the action list
      // overflow, every step then scrolls, and each one landed instantly.
      // That instant seat IS the jump: same follow policy as the menu, with
      // the tween switched off.
      smoothScroll: MotionPolicy.enabled
      interactive: false
      // Library highlight glides for focus moves, filtered or not
      // - same gate as MenuPanel, narrowed to the cursor-row rule every panel
      // with in-flow slots keeps: the bar snaps while the focused row carries
      // an unfolding confirm, because it rides that row's height.
      highlightMotion: MotionPolicy.enabled && !confirmStage.isArmed(panel._confirmKeyAt(list.currentIndex))
      // Never learn while a slot is open OR still folding shut (see
      // LauncherPanel): the slot is in-flow under the row, so an inflated
      // height would poison the table's average and the fit would resolve
      // against a height no row carries again. `slotInFlight` and not `armed`,
      // because the collapse outlives the cancel by a whole slot animation.
      measureGuard: idx => !panel.slotInFlight
      // Height table keyed by row identity. A submit re-sorts `results` on
      // every keystroke, and the rows are two lines only when a sub is
      // present, so index keys would hand a measured height to whichever row
      // slid into that slot. The key is the action id, the same field
      // objectProp names, and `keyedRows` refuses a set with a missing or
      // repeated id, so the keys are unique by the time they reach here. The
      // index fallback is what keeps a row renderable for a record the key
      // lookup would rather not name.
      rowIdentity: index => String(actionModel.values[index]?.id ?? index)
      // Identity epoch for the height table, counted by the panel (see
      // identityRevision): it advances whenever the key SEQUENCE changes, so
      // a re-rank that keeps the same count and the same first and last
      // action still moves it and prunes what the new key set no longer
      // claims.
      identityRevision: panel.identityRevision
      // NO trailing space here, and this is the whole of the "the power menu
      // scrolls a couple of pixels instead of showing every action" bug.
      //
      // trailSpace is a VIEW FOOTER: it lives inside contentHeight, so it is
      // real content the card must own room for. `exactListH` does own it -
      // fitHeight adds the trail to the last row's bottom edge before testing
      // it against `avail` (List.qml:687). But the card's resting region
      // falls back to MODEL math - modelContentH / snappedListH through
      // RowMetrics, which sums rows and inter-row gaps and knows nothing
      // about a list's footer. So the two disagree by exactly the trail, and
      // the fallback wins on every open: PanelCard.show() drops _restingFitH
      // and restingBufH, and nothing re-latches the fit until `exactListH`
      // CHANGES - which on a reopen with the same six actions it does not.
      //
      // Measured live on this panel (six actions, 47px rows, trail 2):
      //   open        contentHeight 294, viewH 292, over 2, region 292
      //   after a keystroke and back: contentHeight 294, viewH 294, over 0
      // The 2px that reappears on every open is the footer's, and the last
      // row is cut by it. outerPad below the region is already the single
      // bottom-gap authority (the same reason MenuPanel.qml:3823-3826 holds
      // its list at 0, as the launcher, clipboard and wallpaper picker do):
      // an in-content pad stacks with it while the region does not know.
      trailSpace: 0
      clip: true
      // The list reveals the armed row's confirm: the claim the card grows
      // for is the list's (see slotRegionH above), and the seat is the list's
      // to take when the row does not fit the region.
      autoRevealEnabled: true
      delegate: Item {
        id: row
        required property int index
        // A ScriptModel exposes exactly one role, and it is the record
        // itself: modelData IS the row, not a wrapper carrying it under a
        // payload key and not a per-row delegate context object. The identity
        // is reachable as modelData.id, which is the field objectProp names.
        required property var modelData

        // Resting line heights from the RECORD (sub presence) and the font
        // metrics, ceil'd to the line box - the same floor the launcher entry
        // carries (LauncherEntry.qml:129-152). A newborn delegate has not
        // polished, so its Texts report no implicit height, the label column
        // measures 0 and the row sits at the Ui.rowMinH floor until they do.
        //
        // Measured on this panel, at delegate birth with six actions loaded:
        // rows 34,34,34,34,34,34 (true content 216) before the polish,
        // 47,47,47,47,47,47 (294) after - so the growth is real, 13px a row.
        //
        // It is NOT what made the card short, and the distinction is the
        // reason this floor is hardening rather than the fix: `exactListH`
        // TRACKS it. Writing one delegate's height by hand, changing nothing
        // else, moved the card's fit by exactly the 20px written
        // (294 -> 314), with the fit equal to the true content on both
        // sides - so the fit's read of `itemAtIndex(i).height` is a real
        // dependency and the card recovers on its own. See trailSpace above
        // for the 2px that actually did not recover.
        //
        // What the floor buys is that the row's height is the same number at
        // birth and at rest, so the height table's first measurement of a row
        // is the row's real one and the selection bar - which rides the
        // cursor row's height - does not jump on the frame the text
        // polishes. Same argument as LauncherEntry's.
        //
        // These are the COLUMN's floor, not its height: labelCol still grows
        // to the real line box (see labelCol), so a font whose Text box
        // exceeds the metric is never clipped.
        // One read of the sub line, hoisted so the floor below and the Text
        // that paints it cannot disagree about presence.
        readonly property string subText: row.modelData ? String(row.modelData.sub ?? "") : ""
        // The action's own label, which is what the confirm slot names: the
        // copy belongs to the row that is showing it, not to a card-level
        // stage that could outlive the row it was armed for.
        readonly property string actionLabel: row.modelData ? String(row.modelData.label ?? "") : ""
        FontMetrics {
          id: labelFontMetrics
          font.pixelSize: Ui.fontL
          font.family: Ui.fontFamily
        }
        FontMetrics {
          id: subFontMetrics
          font.pixelSize: Ui.fontXs
          font.family: Ui.fontFamily
        }
        readonly property real labelLineH: Math.ceil(labelFontMetrics.height)
        readonly property real subLineH: Math.ceil(subFontMetrics.height)
        readonly property real linesH: labelLineH
          + (row.subText !== "" ? 1 + subLineH : 0)

        width: ListView.view ? ListView.view.width : 240
        // The confirm slot is in-flow under the row, so the row grows with it
        // 1:1 - the height tracks the slot's open/close animation, the same
        // linear sum every other row with a dropdown keeps.
        readonly property real confirmSlotH: confirmSlot ? confirmSlot.height : 0
        readonly property real slotMotionMs: confirmSlot && (confirmSlot.open || confirmSlot.closing)
          ? confirmSlot.slotMs : 0
        height: Math.max(Ui.rowMinH, mainLine.height + 2 * Ui.rowPadV) + row.confirmSlotH
        // Always transparent: the List sliding highlight bar paints the
        // selection behind the rows (see common/ui/List). Same as menu Entry.
        Rectangle { anchors.fill: parent; color: "transparent" }
        Item {
          id: mainLine
          anchors.left: parent.left; anchors.right: parent.right; anchors.top: parent.top; anchors.topMargin: Ui.rowPadV
          anchors.leftMargin: Ui.m; anchors.rightMargin: Ui.m
          height: labelCol.height
          Icon {
            id: iconImg
            visible: (row.modelData ? String(row.modelData.icon ?? "") : "") !== ""
            anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter
            name: row.modelData ? String(row.modelData.icon ?? "") : ""
            colorKey: "foreground_0"
            size: 20
          }
          Column {
            id: labelCol
            // The resting height, from the record and the font metrics (see
            // linesH), so it reads the same before and after the delegate
            // polishes. implicitHeight is the floor's other side: it is the
            // live line box, 0 until the polish, and it stays the authority
            // for a font whose metrics understate it.
            height: Math.max(implicitHeight, row.linesH)
            anchors.left: iconImg.visible ? iconImg.right : parent.left; anchors.leftMargin: iconImg.visible ? 8 : 0
            anchors.right: parent.right; anchors.rightMargin: 10; anchors.verticalCenter: parent.verticalCenter
            spacing: 1
            Text {
              width: parent.width
              text: row.modelData ? String(row.modelData.label ?? "") : ""
              color: Ui.tint("foreground_0", 1)
              font.pixelSize: Ui.fontL
              font.family: Ui.fontFamily
              elide: Text.ElideRight
            }
            Text {
              width: parent.width; visible: row.subText !== ""
              text: row.subText
              color: Ui.tint("foreground_1", 0.55)
              font.pixelSize: Ui.fontXs
              font.family: Ui.fontFamily
              elide: Text.ElideRight
            }
          }
        }

        // Staged confirm under the row that asked for it, the same slot the
        // clipboard, launcher, pass and wallpaper-picker rows carry. Stage 1
        // is the hint the activation bought; stage 2 is the second one, and
        // only confirmPending() runs anything.
        ConfirmSlot {
          id: confirmSlot

          anchors.left: parent.left
          anchors.right: parent.right
          anchors.top: mainLine.bottom
          // Keyed by the action's stable id (modelData.id, the field
          // objectProp names), never by row index: the slot follows its
          // action across a filter resort and reads 0 for every other.
          open: confirmStage.stageFor(String(row.modelData?.id ?? "")) > 0
            && PowerMenu.isDestructive(row.modelData ? row.modelData.action : "")
          stage: confirmStage.stageFor(String(row.modelData?.id ?? ""))
          // The pointer edge, same body as the Enter advance above.
          onConfirmed: panel.confirmByKey(String(row.modelData?.id ?? ""))
          confirmText: row.actionLabel === "" ? "Confirm" : "Confirm " + row.actionLabel
          // The label is config-supplied plain text spliced into
          // StyledText copy: escape it in both lines that render
          // markup. confirmText above is PlainText and stays raw.
          hintText: row.actionLabel === "" ? "Press Enter to confirm" : "Press Enter to confirm " + KeyHint.escape(row.actionLabel)
          armedText: "<b><u>Press Enter again to confirm " + (row.actionLabel === "" ? "this action" : KeyHint.escape(row.actionLabel)) + "</u></b>"
          // The claim on the list - the card's `slotOpen` - is released here,
          // at the slot's terminal edge, and not when the row stops being
          // armed. See closeConfirm for what the earlier edge cost.
          onCloseFinished: panel.releaseReveal(row.index)
        }

        // A row that is destroyed mid-collapse takes its slot's grace timer
        // with it, so `closeFinished` never arrives for it; without this the
        // claim would name a row that is no longer on screen.
        Component.onDestruction: panel.releaseReveal(row.index)
      }
    }
    Text {
      anchors.centerIn: parent
      visible: list.count === 0 && PowerMenu.visible
      text: PowerMenu.query !== "" ? "No matches" : "Empty"
      color: Ui.tint("foreground_1", 0.4)
      font.pixelSize: Ui.fontS
      font.family: Ui.fontFamily
      font.italic: true
    }
  }

  function probeFocus() { return focusCtrl.probe() }

  // Config or dispatch fault. Plain text, so a verdict read off the wire
  // never renders as markup. The one box left below the list: the staged
  // confirm is a row slot now, so the card reserves room only for this.
  Notice {
    id: faultNotice

    anchors.left: parent.left
    anchors.right: parent.right
    anchors.top: listBox.bottom
    anchors.topMargin: Ui.s
    tone: "danger"
    message: panel.faultMessage
  }

  PointerGuard {}
}
