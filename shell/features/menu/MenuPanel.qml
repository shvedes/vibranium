pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Quickshell
import qs.common
import qs.features.menu
import Vibranium.Common.Core 1.0
import Vibranium.Common.Menu 1.0
import Vibranium.Common.Ui 1.0

// The menu card. Compact "name | value" list under a full-width filter,
// key-hint footer below.
//
// Keep-bespoke root: stays a plain Rectangle instead of PanelCard.
//
// The reason is only the grid. PanelCard answers the other two blockers:
// `rowLimit` carries the ten-row resting cap, and `rowHeightFn` is the hook
// for per-text row estimates, called ahead of the
// label/sub vocabulary (PanelCard.rowLimit, PanelCard.rowHeightFn). A stale
// "cannot be shared" note is worse
// than none - it authorizes a second implementation of the sizing rule
// without anyone having to argue for it, which is how that rule drifted and
// how a summoned card came to paint the previous menu's height.
//
// Grid is the part PanelCard has no concept of at all. The trajectory
// machinery below (hold, animated height, generation counters) is the second
// reason it cannot be declarative: a card's size is a function of the
// present, and this panel's is a function of history. Converging the two is
// real work and is not implied by a bug fix; see the sizing rule, which is
// stated once in modelListH rather than once per chain.
//
// KEYBOARD MODEL (list-first):
// One Keys handler on the panel root serves both modes - events bubble up
// from whatever holds focus (the filter TextInput in filter mode, a plain
// sink item in list mode). The field consumes printable characters itself
// while focused; everything it declines lands here and drives the list.
// In list mode printable keys flip into filter mode with that key applied.
//
// arrows/tab move selection (dropdown-aware)
// pgup/pgdn same one-row step as up/down
// home/end first/last selectable row
// enter activate / pick option
// + - left right step number/range rows
// ctrl+i expand description
// esc de-focus filter / clear query -> collapse -> back -> close
// backspace same chain as esc, but only while the field is inactive;
// with the field active (or an inline editor open) it is the
// field's, because text under the caret is not a row
// delete arm the filter from list mode
// any typing filters across every page of the bundle
// "/" quick-filters the CURRENT page (sub/desc/options)
//
// SPLIT MAP (one owner each, no behavior change): this file stays the root
// and owns all panel state. Extracted responsibilities: MenuPanelRowSync and
// MenuPanelRowInstall (row-set delivery and install), MenuPanelFrameTrace
// (diagnostic frame samplers), MenuPanelKeyRoute (key dispatch, +/- hold
// cadence and deferred query publishing), MenuPanelHeightFlow (page
// transitions, fit latches and the card height tween), MenuPanelViewTree
// (list/grid views, page slide and empty-state chrome),
// MenuPanelResultFade (result handoff, mode fade and reveal timelines),
// MenuPanelActivation (result landing, activation and commit/escape chains)
// and MenuPanelProbe (on-demand `menu probe` sampler). The root keeps the
// grid geometry, sizing rules, filter field and selection/seat policy.
Rectangle {
  id: panel

  // Shell chrome follows Hypr rounding like every other surface.
  radius: RoundingPolicy.radius

  // Ceiling handed down by the view (70% of screen height).
  property real maxHeight: 600

  // Focus is unified via PanelFocus (qs.common) so list/filter ownership
  // matches Launcher/PowerMenu. Editor rows still win over the field.
  PanelFocus {
    id: focusCtrl
    // Qualified by the root id: an unqualified `searchField` here names
    // PanelFocus's own property, so the assignment was a self-binding the
    // engine drops as a loop - leaving the gate with no field and the "/"
    // filter armed but never focused.
    searchField: panel.searchField
    serviceVisible: Menu.open
  }
  property alias mode: focusCtrl.mode
  // Public handle for the list view (debug verbs drive cursor/scroll
  // through it); ids are component-scoped, so external callers need this.
  property alias listView: viewTree.listHandle

  readonly property string currentPageId: Menu.frame ? Menu.frame.id : ""
  readonly property bool searching: Menu.searching
  // "/" quick-filter: the service publishes the arm (scopedActive) and the
  // live view state (scopedSearching = armed AND a query exists). Derive the
  // view from the query-aware state: arming the field alone changes no rows
  // and no geometry. Field routing and filter chrome read the arm instead.
  readonly property bool scopedSearching: Menu.scopedSearching

  // Sliding-highlight motion gate: the selection bar glides for pure
  // focus shifts between resting rows, including while a query is
  // present - entry-to-entry moves animate the same filtered or not.
  // The focused row's slot still gates resize tracking, but a move to
  // another row keeps the native highlight glide while the old slot closes.
  readonly property bool highlightMotion: MotionPolicy.enabled
    && !panel.cursorSlotOpen && !panel._swapping
    // The first spawn sizes the card and its rows for the first time in the
    // process. Until that entrance settles, row geometry is provisional and
    // the bar's Behavior would ease from it to the settled row - the focused
    // background sliding into place on the first open only. Later opens have
    // warm geometry, so the gate is spent after the first show.
    && (panel.shown || panel._everShown)

  // Cursor-row slot state (model-level, synchronous): only the focused
  // row's own slot suppresses height animation. A slot left behind on
  // another row must not freeze the bar mid-move; the handoff uses the
  // closing slot duration and finishes natively. Reads the model, never
  // delegates, so it flips the same tick as the index.
  readonly property bool cursorSlotOpen: {
    Menu.rev
    const view = panel.listView
    const idx = view ? view.currentIndex : -1
    const it = idx >= 0 && idx < panel.rowsModel.length ? panel.rowsModel[idx] : null
    return it ? (Menu.infoOpen(it) || Menu.isExpanded(it)) : false
  }

  // --- grid pages ---

  // The page deciding rendering layout: while searching, results inherit
  // the ENTRY page's mode (an emoji bundle filters within its own grid);
  // otherwise the current page decides.
  function layoutPage() {
    const pg = MenuLib.layoutPageOf(Menu.bundle, panel.searching, panel.installedPage,
      Menu.pageById, panel.currentPageId)
    // A summon has a bundle and an entry page before it has an installed page
    // or a frame id. Without this fallback the first width pass measures the
    // grid page as a LIST (its long keyword labels), settles on a wider card,
    // and then re-measures to the grid's own width - resizing the grid along
    // the way. The bundle entry is the page this open is about to show.
    return pg || (Menu.bundle ? Menu.bundle.byId[Menu.bundle.entry] : null)
  }

  readonly property bool gridMode: {
    const pg = panel.layoutPage()
    return !!pg && pg.layout === "grid"
  }

  // Cell side hint from the layout page; the library owns the floor that
  // keeps a degenerate declaration usable.
  readonly property real gridCellSpec: MenuLib.gridCellSpec(panel.layoutPage())

  // Columns fit the card's inner width; cells stretch to fill it exactly,
  // staying square-ish via the shared side length.
  // The grid's column count and side come from the SETTLED width. Reading the
  // animated width made a cold summon fit at the previous page's width (4
  // columns, side 55) and then refit when the tween reached 8 columns / side
  // 49 - the bottom row was cut and the card shrank a few frames later.
  readonly property var gridGeometry: MenuLib.gridGeometry(
    panel.widthTarget, Ui.outerPad, panel.gridCellSpec)
  readonly property int gridCols: panel.gridGeometry.cols
  readonly property real gridSide: panel.gridGeometry.side

  // Frozen chrome slots so the row diff treats spacers as unchanged
  // between recompositions (identity, not value, is compared).
  property var _gridPool: MenuLayout.createPool()

  // Weave section headers into a flat cell list: a new section tag starts
  // a fresh row with a full-width header slot followed by invisible
  // spacers up to the next column boundary. `cols` defaults to the live
  // layout; startup preload passes the deterministic count derived from
  // the page declaration so a closed-window weave matches what the open
  // card will compute.
  function composeGridRows(items, cols) {
    return MenuLayout.composeGridRows(_gridPool, items,
      cols !== undefined ? cols : panel.gridCols)
  }

  // Both ends of the model come from the lib's one edge scan; the
  // selector is this panel's because it is also what List.isSelectable
  // and the grid's own cursor are handed.
  function firstSelectableIndex() {
    return MenuLib.selectableEdge(panel.rowsModel, panel.isSelectableIndex, false)
  }

  function lastSelectableIndex() {
    return MenuLib.selectableEdge(panel.rowsModel, panel.isSelectableIndex, true)
  }

  // The page record this panel LAID OUT, with the row set below it. Written in
  // one place - the install (recomputeRows) - and read by every layout answer
  // that needs the page: the width engine's declared width and the row-sync
  // plan. Deliberately NOT Menu.page (a binding over pageId) and not
  // Menu.frame: both still name the outgoing page while a change handler runs,
  // which is how the card came back from the idle timer list (declared 340)
  // carrying that width onto the page it returned to.
  property var installedPage: null
  property string installedPageId: ""

  // The page's rows: every declared row stays installed, and one that cannot
  // be used renders muted (Menu.isUnavailable). Managed identity-stable model
  // (a naive binding would rebuild delegates mid-interaction).
  property var rowsModel: []
  // Bumped on a search/filter mode edge. A nested row that sees a new value
  // is being torn down by the projection swap, not left by a child step, so
  // it must not fold the outgoing child's canonical state (Entry.qml reads
  // this through _projectionRev).
  property int projectionRev: 0
  property var _seenBundle: null

  // Page transitions, fit latches and the one card height tween live in
  // MenuPanelHeightFlow. The panel aliases every state property and forwards
  // the same function names, so row sync, install, keyboard routing, probes
  // and the Menu singleton see one state store with unchanged contracts.
  readonly property Timer showGateTimer: showGate
  readonly property NumberAnimation widthAnimHandle: widthAnim
  readonly property Timer rowsMotionTimer: rowInstall.rowsMotionTimer

  MenuPanelHeightFlow {
    id: heightFlow

    panel: panel
    listBox: panel.listBox
    pageHost: panel.pageHost
    rowsMotionTimer: panel.rowsMotionTimer
    list: panel.list
    shown: panel.shown
    _everShown: panel._everShown
    searching: panel.searching
    scopedSearching: panel.scopedSearching
    _modeRestoreFitOwned: panel._modeRestoreFitOwned
    _handoffReveal: panel._handoffReveal
    _scopedReturnOpen: panel._scopedReturnOpen
    _resultReveal: panel._resultReveal
    _spawnArmed: panel._spawnArmed
    _spawnSettledH: panel._spawnSettledH
    regionChromeH: panel.regionChromeH
    renderedListH: panel.renderedListH
    screenMaxListH: panel.screenMaxListH
    cappedAvailH: panel.cappedAvailH
    availListH: panel.availListH
    _slotRegionH: panel._slotRegionH
    _claimListH: panel._claimListH
    _widthNow: panel._widthNow
    widthTarget: panel.widthTarget
    _pageSlideOpacity: panel._pageSlideOpacity
    gridMode: panel.gridMode
    rowsModel: panel.rowsModel
    installedPage: panel.installedPage
    _rowsMoving: panel._rowsMoving
  }

  property alias _latchedListH: heightFlow._latchedListH
  property alias _fitPending: heightFlow._fitPending
  property alias _fitTransGen: heightFlow._fitTransGen
  property alias _fitGen: heightFlow._fitGen
  property alias _fitFromH: heightFlow._fitFromH
  property alias _transitionGen: heightFlow._transitionGen
  property alias _transitionActive: heightFlow._transitionActive
  property alias _summoning: heightFlow._summoning
  property alias _summonSpawnPending: heightFlow._summonSpawnPending
  property alias _navInGate: heightFlow._navInGate
  property alias _heightAnimating: heightFlow._heightAnimating
  property alias _committedListH: heightFlow._committedListH
  property alias _animatedListH: heightFlow._animatedListH
  property alias _heightTargetH: heightFlow._heightTargetH
  property alias _heightAnimGen: heightFlow._heightAnimGen
  property alias _restoreSlotStartH: heightFlow._restoreSlotStartH
  property alias _searchReturnOpen: heightFlow._searchReturnOpen
  property alias _pendingSlideDepth: heightFlow._pendingSlideDepth
  readonly property alias exactListH: heightFlow.exactListH
  readonly property NumberAnimation heightAnim: heightFlow.heightAnim

  function _restingFallbackH() { return heightFlow._restingFallbackH() }
  function _currentListH() { return heightFlow._currentListH() }
  function _invalidatePageCallbacks() { return heightFlow._invalidatePageCallbacks() }
  function beginPageTransition(summon) { return heightFlow.beginPageTransition(summon) }
  function _finishPageTransition(gen) { return heightFlow._finishPageTransition(gen) }
  function _startHeightTransition(target, gen, fromH) {
    return heightFlow._startHeightTransition(target, gen, fromH)
  }
  function finishHeightTransition() { return heightFlow.finishHeightTransition() }
  function _modelListH() { return heightFlow._modelListH() }
  function _resolveFit(fit, fitGen, transitionGen) {
    return heightFlow._resolveFit(fit, fitGen, transitionGen)
  }

  MenuPanelRowSync {
    id: rowSync

    panel: panel
    list: panel.list
    grid: panel.grid
    metrics: metrics
    rowInstall: rowInstall
  }

  MenuPanelRowInstall {
    id: rowInstall

    panel: panel
    list: panel.list
    listBox: panel.listBox
    grid: panel.grid
    searchField: panel.searchField
    widthAnim: widthAnim
    rowSync: rowSync
  }

  // Keyboard routing, +/- hold cadence and deferred query publishing live in
  // MenuPanelKeyRoute; the panel owns all selection, focus and query state
  // and keeps thin forwarders under the same names for probes and callers.
  MenuPanelKeyRoute {
    id: keyRoute

    panel: panel
    list: panel.list
    grid: panel.grid
    focusCtrl: focusCtrl
    searchField: panel.searchField
  }

  // Result handoff and mode-fade timelines live in MenuPanelResultFade;
  // the panel aliases its progress properties and forwards its functions.
  MenuPanelResultFade {
    id: resultFade

    panel: panel
    focusCtrl: focusCtrl
  }

  // Result landing, activation and commit/escape chains live in
  // MenuPanelActivation; every state read and write is routed through panel.
  MenuPanelActivation {
    id: activation

    panel: panel
    list: panel.list
    grid: panel.grid
    focusCtrl: focusCtrl
    searchField: panel.searchField
  }

  // `menu probe` ground truth lives in MenuPanelProbe; called on demand only.
  MenuPanelProbe {
    id: panelProbe

    panel: panel
    list: panel.list
    grid: panel.grid
    listBox: panel.listBox
    filterBar: filterBar
    pageHost: panel.pageHost
    searchField: panel.searchField
  }

  function rowSyncPlan(intent, rowCount, modeRestore) { return rowSync.rowSyncPlan(intent, rowCount, modeRestore) }
  function recomputeRows(intent, sameTurn, modeRestore) { return rowSync.recomputeRows(intent, sameTurn, modeRestore) }
  function _anyRowOpen(rows) { return rowSync._anyRowOpen(rows) }
  function _restFitReady() { return rowSync._restFitReady() }
  function _anyRowMoving() { return rowSync._anyRowMoving() }
  function _fitModelFromPending() { return rowSync._fitModelFromPending() }
  function _tryFit() { return rowSync._tryFit() }
  function queueFit(fromH) { return rowSync.queueFit(fromH) }
  function fitFromModel() { return rowSync.fitFromModel() }
  function keySeq(rows) { return rowSync.keySeq(rows) }
  function keyedRows(candidate) { return rowSync.keyedRows(candidate) }
  function cursorIndexAfter(fromIndex, next) { return rowSync.cursorIndexAfter(fromIndex, next) }
  function _writeRecords(records, keepRow) { return rowSync._writeRecords(records, keepRow) }
  function _quiesceLoad() { return rowSync._quiesceLoad() }
  function _quiesceStore(state) { return rowSync._quiesceStore(state) }
  function _quiesceDisarm() { return rowSync._quiesceDisarm() }
  function _quiesceArm() { return rowSync._quiesceArm() }
  function _quiesceReady() { return rowSync._quiesceReady() }
  function _releaseSwap() { return rowSync._releaseSwap() }
  function _sameRecords(records) { return rowSync._sameRecords(records) }
  function _invalidatePendingRows() { return rowSync._invalidatePendingRows() }
  function _clearCursorForSwap(records) { return rowSync._clearCursorForSwap(records) }
  function _cursorSurvives(records) { return rowSync._cursorSurvives(records) }

  // Diagnostic: the plan the most recent install was resolved with. Not
  // read by any binding, so publishing it costs the install nothing.
  property var _lastSyncPlan: null

  // A pending fit can commit a measurement only once every motion that would
  // move a delegate has stopped and the view can actually measure. Those are
  // live states, so the answer is a derivation rather than the outcome of a
  // bounded poll: a tween that outlasts a retry budget used to leave the card
  // sized from the fit it was waiting to replace. The predicate reads the
  // delegate scan and the count inside the binding, so QML re-arms it on the
  // row, slot and install edges that change the answer. Geometry and count
  // get explicit re-arms too (see the list Connections below) for the case
  // where a measurement fails while this verdict stays true.
  readonly property bool _fitSettled: !list.inSwap && !Menu.slotClosing
    && panel.expansionNeedH <= 0 && !panel._anyRowMoving()
    && list.count === (panel.rowsModel || []).length
    && panel.availListH > 0 && list.width > 0 && list.height > 0

  on_FitSettledChanged: if (panel._fitSettled) panel._tryFit()

  // The one thing the add/remove transitions read (see the transition
  // block on `list` and, for grid pages, on GridList). Published from the
  // plan and from nothing else: a second writer would be a second policy.
  property bool syncAnimated: false
  // The record array the model shows. This array IS the model's whole data
  // path and _writeRecords is its only writer. The records are the panel's
  // own row objects rather than wrappers beside them: the views hand the
  // delegate the record whole and in one role, so a wrapper is a second
  // object per row that every field read in Entry and GridCell would have
  // to unwrap first.
  property var _records: []
  // Plain array model: both views read panel._records directly, so an install
  // is one array assignment the views diff by index - fresh records rebind
  // each slot in place and only the tail beyond the new end leaves. A keyed
  // ScriptModel with pooled reuse instead leaves removed rows visible in one
  // slot on wholesale fresh swaps (proven by probe).
  // Identity epoch for List's height table. A plain array reports neither
  // a revision nor a key-set flag, so the panel owns the counter, and it
  // advances at the model's single write site rather than from a binding
  // over the value it reads - that is a loop, and the engine warns about
  // it on every pass.
  //
  // It advances only when the key SEQUENCE changed, so a payload-only
  // change keeps the measured heights and a key-set change prunes the
  // rows the new key set no longer claims. A counter rather than the
  // sequence itself because List.identityRevision wants a revision that never
  // repeats an earlier value, and walking back into a page returns to the
  // sequence that page had before - which is ordinary here, every page has
  // its own rows and the user visits them repeatedly.
  property int _epoch: 0
  property var _lastSeq: ""
  // Memo for keySeq: the joined sequence is recomputed only when the array
  // instance changes -> same string, no behavior change.
  property var _keySeqSrc: null
  property string _keySeqVal: ""
  // Tracked open-slot row: uid plus index of the row holding expanded or
  // info-open state -> onRevChanged checks it O(1), scans only when absent.
  property string _openSlotUid: ""
  property int _openSlotIdx: -1
  readonly property int identityRevision: panel._epoch
  // Display model: a ScriptModel over `_records`. Reassigning `values` diffs
  // the row set inside the model rather than resetting the view, so a row
  // that appears or disappears with a condition is INSERTED or REMOVED, and
  // the view's transitions run on those - which is what makes a conditional
  // reveal animate.
  //
  // A plain array cannot say that. Assigning one resets the model: every
  // delegate is destroyed and rebuilt, so there is no arriving or leaving
  // row for a transition to act on, and the cursor - which the reset takes
  // to the head with it - goes with it. The keyed rows and the identity
  // epoch above are the other half of the same contract: the epoch says
  // when the KEY SEQUENCE changed, which is what the view's height table
  // needs, and the model says WHICH ROWS changed, which is what the
  // transitions need.
  ScriptModel {
    id: listModel
    values: panel._records
    // The identity keyedRows mints, lifted onto the row itself so the
    // record the delegate receives IS the row and the body reads
    // `modelData.<field>`.
    objectProp: "uid"
    // Identity compares a payload by reference, which is what these rows are
    // built under: the menu mints fresh row objects every pass, so a payload
    // change is always a new reference. The default (Structure) would compare
    // by content instead.
    comparisonMode: ObjectComparison.Identity
  }
  property bool _rowsPending: false
  property var _pendingCandidate: null
  // The two answers travel together, so the deferred install cannot
  // receive one without the other.
  property var _pendingPlan: null
  property int _pendingGen: 0
  property int _swapGen: 0
  property int _swapPendingGen: -1
  property bool _swapping: false

  // The key sequence the identity epoch compares on, and the open-time
  // reconcile compares the model against. Folded from the row array this
  // panel owns.
  //
  // NUL separates the keys, and MenuLib.uidKey strips every control
  // character out of an item id and a page id (MenuLib.js:343, because the
  // verdict channel a uid reaches is line-oriented), so a row uid cannot
  // hold one and the join cannot forge a boundary between two rows. The
  // one raw string that reaches a uid is a grid section label, woven into
  // "hdr:" + label; a NUL in one would make two different row sets share a
  // sequence, which costs a missed reconcile and a table that re-learns -
  // never a wrong install.

  // Quiesce handshake for motionless installs. Back-to-back array
  // assignments while the view is still applying the previous one would
  // strand delegates under the keyed model: extra children that keep showing
  // at stale positions, so two rows read as overlaid in one slot. Healthy
  // loops apply within the gaps the debounce already leaves and never trip
  // this; starved loops serialize instead of corrupting. Motion installs
  // never gate (transitions churn legitimately) and the wait is bounded, so
  // filtering can never freeze.
  property bool _quiesceArmed: false
  property int _quiesceEvents: 0
  property int _quiesceSeen: 0
  property double _quiesceArmedAt: 0
  readonly property int _quiesceWaitMs: 2000

  // The four gate values the rules read, and the write that puts a decided
  // state back. MenuQuiesce owns what they become; these properties are the
  // reactive half.
  function _installRows(records, plan, generation, sameTurn) { return rowInstall._installRows(records, plan, generation, sameTurn) }
  function _queueRows(records, plan, defer, sameTurn) { return rowInstall._queueRows(records, plan, defer, sameTurn) }
  function syncRowsList(candidate, plan, records, sameTurn) { return rowInstall.syncRowsList(candidate, plan, records, sameTurn) }
  function _reweaveOnWidth() { return rowInstall._reweaveOnWidth() }
  function _trackedOpenIdx() { return rowInstall._trackedOpenIdx() }
  function _scanOpenSlot() { return rowInstall._scanOpenSlot() }

  // Arm the latch and start its window together: the sync that arms it is
  // the one whose install makes the rows move.
  property bool _rowsMoving: false

  // `plan` is rowSyncPlan's answer, handed in by the one entry point that
  // has the intent and the row count (recomputeRows). This function installs
  // it and never re-derives it.

  // Column-count changes (card settling after summon, resizes) invalidate
  // woven header/spacer slot positions - recompose once the width stops
  // moving rather than chasing every animation frame.
  property int _seenGridCols: 0

  onGridModeChanged: {
    // Renderer swap mid-summon rebinds the views' models (list model goes
    // null <-> array), and a native rebind seats head on rows the
    // install below is about to replace. Clear while the launch is still
    // settling so the write below starts empty too; the landing seats head.
    if (Menu.open && panel._summonSeat) panel._clearCursorForSwap()
  }

  onGridColsChanged: {
    if (!Menu.open || panel.searching) return
    if (panel._seenGridCols === panel.gridCols) return
    // No width ease to ride (motion off, or no tween in flight): the
    // geometry is final now, so re-weave in this turn and publish card
    // and rows together. A live glide owns the width; its landing edge
    // does the re-weave once, on the final column count.
    if (!panel.shown || !MotionPolicy.enabled || !widthAnim.running)
      panel._reweaveOnWidth()
  }

  onSearchingChanged: {
    panel.projectionRev++
    // A new query is a newer cursor intent than the seat the previous exit
    // was restoring; the row target must not fight the projection's head.
    if (panel.searching) list.dropKeepRow()
    // A query is the user asking for something else, so the launch that
    // wanted the head is over - whether or not the projection ever moves
    // the cursor, which a query with no hits does not.
    panel._summonSeat = false
    // Only ENTERING search retires the page's claim. This handler also runs
    // on the erase edge, when the restore install re-arms the claim for a
    // still-expanded row. Teardown there drops that claim, leaves the card at
    // the resting size and strips the region from the open dropdown.
    if (panel.searching) {
      // Grid pages seat their cursor on GridList, not List. Reading List here
      // saved -1, and the search-exit restore only starts its fade-in when a
      // seat was saved, leaving a grid card blank after the query was erased.
      const at = panel.gridMode ? Math.max(0, grid.currentIndex) : list.currentIndex
      panel._searchReturnIdx = at
      panel._searchReturnPage = Menu.frame ? Menu.frame.id : ""
      panel._restoreSeatPending = at >= 0
      const saved = panel.rowsModel[at]
      panel._searchReturnUid = saved ? String(saved.uid) : ""
      // The live contentY can already be a transient: entering search takes
      // focus, and a follow may centre the row before this handler runs. The
      // page's remembered frame is the seat the user actually left, so use
      // it when it names the same row; otherwise the live offset is all
      // there is.
      const remembered = Menu.frame ? Menu.savedFor(Menu.frame.id) : null
      const sameRow = !!(remembered && saved
        && String(remembered.uid) === String(saved.uid))
      panel._searchReturnY = panel.gridMode ? -1
        : sameRow ? (typeof remembered.y === "number" ? remembered.y : -1)
        : list.contentY
      panel._searchReturnOpen = !!saved
        && (Menu.isExpanded(saved) || Menu.infoOpen(saved))
      panel._modeReturnGrows = panel._modeWillGrow(list.currentItem)
      panel._beginModeRestore("search")
      list.viewToTop()
    } else {
      panel._pinModeRestoreFloor(panel._searchReturnOpen,
        panel._searchClearByResult)
      panel._searchReturnOpen = false
    }
    // QoL: picking a search result clears the bar and returns focus to the list.
    // consumePendingResult already does this for keyboard, but mouse via
    // Entry's "result" jumpTo only resets the service query - the field and
    // mode linger. This handler makes both paths consistent and is idempotent
    // when consumePendingResult has already cleared them.
    // Defer focus/text work outside the navigation event: switching focus
    // synchronously while the Enter that triggered the jump is still
    // delivering would re-fire the same Enter on the new page's first row
    // (e.g. Settings -> General).
    if (!panel.searching && Menu.open) {
      Qt.callLater(() => {
        if (!panel.searching && Menu.open) {
          // A result selection fades the query on its own clock; clearing it
          // here would drop the text in one frame before that fade lands.
          if (searchField.text !== "" && !panel.handoffActive)
            searchField.text = ""
          if (panel.mode === "filter") focusCtrl.grabList()
        }
      })
    }
    // Leaving search replaces the whole projection with the page's rows:
    // an identity swap, not a row appearing or disappearing, and the
    // cursor is re-seated from the page's remembered frame.
    // The card is resized to the page's rows in this turn. Install them in
    // this turn too: a deferred _records would paint the outgoing search
    // projection (separators and all) in the full-page box for a frame.
    // resetSearch writes query, not the field, so this cannot re-enter.
    if (!panel.searching) panel.recomputeRows("rebuild", true)
  }
  onCurrentPageIdChanged: {
    // A row target names a row on the page that saved it. A page change is
    // a newer intent, so the target retires with the old page.
    list.dropKeepRow()
    panel._restoreSlotStartH = -1
    panel._searchReturnOpen = false
    panel._scopedReturnOpen = false
    panel._modeRestoreFitOwned = false
    // A new page means a new row set: any reveal claim from the page being
    // left (an open slot, a search projection) no longer names a row here,
    // and a stale out-of-bounds index would make pursuit scroll the new
    // list into empty space. Drop it before the transition/rebuild below.
    Menu.trace("panel.clear", { site: "pageChange", auto: list.autoRevealIndex })
    list.autoRevealIndex = -1
    list.suspendFollow()
    list.viewToTop()
    let transitionGen = -1
    if (Menu.open) transitionGen = panel.beginPageTransition(false)
    else panel._invalidatePageCallbacks()
    // A new page is a new row set under a slide that masks the refill;
    // the old page's cursor index has no meaning here. Cancel any
    // deferred reveal/install left over from the leaving page first, so
    // it cannot land on the destination page.
    panel._invalidatePendingRows()
    // Install the landing row set in this turn, alongside the resize: the
    // card owns the new box now and a deferred _records would paint the
    // outgoing page's rows into it for a frame.
    panel.recomputeRows("rebuild", true)
    if (transitionGen < 0) return
    // The model reset parks the cursor at the head on its own. With the
    // install now in this turn, seat the frame's remembered row here too so
    // the first painted frame already highlights the link we came back to.
    // The same-turn install closes its own swap before this seat runs, so no
    // later applyFrameState is left to move the cursor again.
    panel.applyFrameState()
    const depth = panel._pendingSlideDepth
    if (depth < 0) return
    // A page that will not tween has nothing to hide the swap behind, so
    // reveal it in this turn too. Deferring the snap left the freshly resized
    // card empty for a frame (cold boot and motion off); a real slide still
    // starts a turn later, masked by its own fade.
    if (listBox.lastDepth === -1 || !MotionPolicy.enabled
      || depth === listBox.lastDepth) {
      panel._pendingSlideDepth = -1
      listBox.slideFor(depth, transitionGen, true)
      return
    }
    Qt.callLater(() => {
      if (transitionGen !== panel._transitionGen
        || !Menu.open || !panel._transitionActive) return
      if (panel._pendingSlideDepth < 0) return
      const pendingDepth = panel._pendingSlideDepth
      panel._pendingSlideDepth = -1
      listBox.slideFor(pendingDepth, transitionGen, true)
    })
  }
  // --- shared mode restore ---
  // Search and the scoped filter project a row set away and hand it back.
  // Their seats differ - global search re-seats from the frame, the filter
  // resolves a uid and a group child - but the geometry contract does not.
  // These four rules live here once so a fix to one mode cannot drift out of
  // the other; the mode handlers only supply their seat and their claim tail.

  // Mode arm: retire any floor left by a previous clear, drop the claim that
  // names a row of the outgoing projection, and hand the dropdown's shrink
  // to the one height tween instead of snapping the card to the resting size.
  function _beginModeRestore(site) {
    panel._restoreSlotStartH = -1
    Menu.trace("panel.clear", { site: site, auto: list.autoRevealIndex })
    list.autoRevealIndex = -1
    list.suspendFollow()
    const from = panel._currentListH()
    const base = panel._restingFallbackH()
    panel._clearResultReveal()
    panel._releaseSlotRegion()
    if (from > base + 0.5 && !panel._heightAnimating
      && !panel._transitionActive && panel.shown && MotionPolicy.enabled)
      panel._startHeightTransition(base, -1, from)
  }

  // Whether the row open at arm time grows the card past the page's resting
  // height. A dropdown that fits the page needs no slot-driven restore: the
  // fit tween owns the card from the projection's height to the page's height.
  property bool _modeReturnGrows: false
  property bool _modeRestoreFitOwned: false

  function _modeWillGrow(row) {
    return !!row && row.settledHeight > panel._modelListH() + 0.5
  }

  // Mode clear with an expanded row: pin the outgoing card height as the
  // floor the restored slot unfolds from. Without it the fit commits the
  // full page resting size on the swap and the last dropdown is cut off.
  // A dropdown that already fits the page is the other case: leave the
  // region clear and let the fit tween carry the card the whole way.
  function _pinModeRestoreFloor(open, blocked) {
    if (!open || blocked || panel.gridMode) return
    if (!panel._modeReturnGrows) {
      // With motion off the fit snaps, so there is no tween to own and no
      // onFinished to retire the gate.
      panel._modeRestoreFitOwned = MotionPolicy.enabled
      return
    }
    panel._restoreSlotStartH = panel._currentListH()
    panel._slotRegionH = panel._restoreSlotStartH
    panel._heightAnimating = false
    heightAnim.stop()
    panel._animatedListH = -1
    panel._heightTargetH = -1
  }

  // The settle edge that retires the floor: the saved row is back under the
  // cursor and its slot has reached the height the fit measured. A landing
  // that superseded the saved seat (`blocked`), or a page change, retires it
  // immediately instead of leaving a waiter parked on a row that never came.
  function _modeRestoreSettled(row, idx, page, blocked) {
    if (panel._restoreSlotStartH < 0 || blocked
      || (page !== "" && Menu.frame && Menu.frame.id !== page)) return true
    return list.currentIndex === idx
      && Math.abs(row.height - row.settledHeight) < 0.5
  }

  // Common geometry completion. The mode handler still owns its own seat and
  // claim choreography; this is the one place the card stops being a mode
  // projection and starts being the page again.
  function _finishModeRestore() {
    panel._restoreSlotStartH = -1
    panel._recommitRestingH()
  }

  // Re-derive the open-slot claim from the CURRENT row set. The service rev
  // handler derives it on state changes; the search restore installs the
  // original rows in a separate pass. Both paths need this derivation so an
  // expanded row always has a reveal claim, a grown card and a region.
  function _rearmOpenSlot() {
    // A mode swap still owes the page its saved seat. Any arm here would read
    // the projection's short viewport and move a row that was already in view;
    // the restore edge clears this gate once the card has settled.
    if (panel._restoreSeatPending) return
    // A nested close holds the claim clear until its restore has settled;
    // re-arming sooner chases a shrinking target and moves the view again.
    if (panel._nestedSeatPending) return
    // A result handoff owns the claim: its group arms it on the expansion
    // edge, when the settled height already includes the dropdown. Re-arming
    // here against the trimmed row would reveal its collapsed top instead.
    if (panel._handoffReveal || !panel._resultRevealReady) return
    let revealIdx = panel._trackedOpenIdx()
    if (revealIdx === -2) revealIdx = panel._scanOpenSlot()
    if (Menu.traceEnabled) {
      let open = []
      for (let i = 0; i < panel.rowsModel.length; i++) {
        const it = panel.rowsModel[i]
        if (it && (Menu.isExpanded(it) || Menu.infoOpen(it)))
          open.push(i + ":" + String(it.id ?? "") + ":" + String(it.uid ?? ""))
      }
      Menu.trace("panel.rearm", {
        found: revealIdx, count: panel.rowsModel.length,
        searching: panel.searching, scoped: panel.scopedSearching,
        auto: list.autoRevealIndex, open: open.join("|")
      })
    }
    if (revealIdx >= 0) {
      list.autoRevealIndex = revealIdx
      if (revealIdx === panel.rowsModel.length - 1) list.revealEnd(revealIdx)
    } else {
      const cur = list.autoRevealIndex
      if (cur >= 0) {
        if (cur >= panel.rowsModel.length) {
          list.autoRevealIndex = -1
        } else {
          const it = panel.rowsModel[cur]
          if (it && !Menu.infoOpen(it) && !Menu.isExpanded(it)) list.autoRevealIndex = -1
        }
      }
    }
  }

  // A mode swap replaces the row set while an open slot keeps expansionNeedH
  // above zero, so the "last slot closed" commit never runs for the restored
  // page. Recommit the resting size from the restored model here instead:
  // _committedListH is the base every size derivation reads, and leaving the
  // projection's one-row latch there made the card and window resize from a
  // height no restored row owns.
  function _recommitRestingH() {
    if (panel._transitionActive || panel._heightAnimating || panel._fitPending) return
    panel._latchedListH = -1
    panel._committedListH = panel._modelListH()
  }

  // One route for every service-side trigger of recompute/refresh/open.
  Connections {
    target: Menu

    // A bash guard verdict landed, so guarded rows appear or disappear
    // under the user exactly like showIf rows do. Same reveal intent, so
    // the same add/remove transitions run; only the 400ms guard debounce
    // in front of it is specific to this mechanism.
    function onGuardWhenChanged() {
      // This reveal is debounced upstream, so publishing it same-turn is
      // safe: sameTurn bypasses the quiesce hold and geometry and rows
      // land together instead of the card resizing a turn before its rows.
      panel.recomputeRows("reveal", true)
    }

    function onResultsChanged() {
      // The projection is the caller's row set here, and whether it is
      // wide enough to install wholesale is the plan's business, not
      // this handler's. Off-search the candidate is the page's own rows
      // and compares equal, so the early return keeps this inert.
      panel.recomputeRows("reveal")
    }

    // The arm itself only owns the field and the key route. Leaving it clears
    // the bar and hands focus back; geometry follows the query-aware state in
    // onScopedSearchingChanged below. Deferred outside the activation event
    // so an Enter that pushes a page cannot re-fire on the new page's row.
    function onScopedActiveChanged() {
      if (Menu.scopedActive || !Menu.open) return
      Qt.callLater(() => {
        if (!Menu.scopedActive && Menu.open) {
          if (searchField.text !== "") searchField.text = ""
          if (panel.mode === "filter") focusCtrl.grabList()
        }
      })
    }

    // Arming the field changes the filter chrome and the key route, not the
    // row set. The projection follows the query-aware state, so this handler
    // runs only when the view actually enters or leaves a filtered set.
    function onScopedSearchingChanged() {
      panel.projectionRev++
      panel._summonSeat = false
      const leaving = !panel.scopedSearching
      if (!leaving) {
        // Arming: remember where on the page the user stood. A nested hit is
        // rendered at the top register while the filter is up and the group
        // row underneath it is unmounted, so this is the only copy of the seat
        // that survives until the page comes back.
        panel._scopedReturnIdx = list.currentIndex
        panel._scopedReturnY = list.contentY
        panel._restoreSeatPending = list.currentIndex >= 0
        const it = list.currentIndex >= 0 && list.currentIndex < panel.rowsModel.length
          ? panel.rowsModel[list.currentIndex] : null
        panel._scopedReturnUid = it && it.uid !== undefined ? String(it.uid) : ""
        panel._scopedReturnPage = Menu.frame ? Menu.frame.id : ""
        panel._scopedReturnOpen = !!it
          && (Menu.isExpanded(it) || Menu.infoOpen(it))
        const rowItem = list.currentItem
        panel._modeReturnGrows = panel._modeWillGrow(rowItem)
        panel._scopedReturnChild = rowItem && rowItem.isGroup
          ? rowItem.childIndex : -1
        panel._beginModeRestore("filter")
      }
      if (leaving) {
        panel._pinModeRestoreFloor(panel._scopedReturnOpen,
          panel._scopedClearByAction)
        panel._scopedReturnOpen = false
      }
      // Arming or clearing the "/" filter trims and restores the CURRENT
      // page's rows: rows leave and come back in place, so this is a
      // reveal like any other. Clearing also restores the full page box in
      // this turn, so the restored rows have to land in it this turn too.
      panel.recomputeRows("reveal", leaving, leaving)
      if (!leaving) return
      // The restored rows are installed now. Arm the reveal on this edge,
      // before the slot's first unfold frame: waiting for a settled waiter
      // let the row grow halfway and made the region publish a height the
      // card had never shown. The row's live height then drives the card.
      const returnRow = panel.rowsModel[panel._scopedReturnIdx]
      // A fit-owned restore keeps the saved scroll fixed while the viewport
      // grows: pursuit would scroll down to keep the short dropdown in view
      // and the final seat would then snap it back. The reveal is armed at
      // the end of that restore instead.
      if (panel._scopedReturnIdx >= 0 && returnRow && Menu.isExpanded(returnRow)
        && !panel._modeRestoreFitOwned)
        list.autoRevealIndex = panel._scopedReturnIdx
      // Seat the captured row back after the page's rows are installed. The
      // uid names the row, not the number it had in the trim; the scroll goes
      // back with it so an expanded group's slot is still inside the viewport.
      Idle.run(() => {
        const idx = panel._scopedReturnIdx
        const y = panel._scopedReturnY
        const uid = panel._scopedReturnUid
        const child = panel._scopedReturnChild
        const samePage = Menu.frame && Menu.frame.id === panel._scopedReturnPage
        panel._scopedReturnIdx = -1
        panel._scopedReturnY = -1
        panel._scopedReturnUid = ""
        panel._scopedReturnPage = ""
        panel._scopedReturnChild = -1
        if (panel._scopedClearByAction) {
          panel._scopedClearByAction = false
          panel._restoreSeatPending = false
          // The filter's fit was queued for the trimmed row set and can never
          // settle while the result's group is open. Retire it so the landing
          // owns the reveal and its settled waiter can run.
          panel._fitPending = false
          panel._fitGen++
          // A flat result's landing owns the reveal: its group expands AFTER
          // the rows are restored and Entry arms the claim on that edge,
          // when the row's settled height already includes the dropdown.
          // Re-arming here would pursue the still-collapsed row's top and
          // leave the page scrolled short of the manual reveal.
          return
        }
        if (Menu.scopedActive || !Menu.open || !samePage) {
          panel._restoreSeatPending = false
          return
        }
        let at = uid !== "" ? panel.indexOfUid(uid) : -1
        if (at < 0) at = idx
        if (at >= 0 && at < panel.rowsModel.length) {
          // A filter that narrowed this group to a non-seatable child left its
          // child cursor at -1. Restore it BEFORE the scroll seat: the group's
          // bar and push are derived from the focused child, so seating the
          // scroll first would be chased by a second offset once the cursor
          // lands on that child again.
          const rowItem = panel.gridMode ? grid.currentItem : list.itemAtIndex(at)
          if (child >= 0 && rowItem && rowItem.isGroup
            && typeof rowItem.childIndex === "number") {
            const kids = rowItem.groupChildren.length
            rowItem.childIndex = Range.clamp(child, 0, Math.max(0, kids - 1))
          }
          if (y >= 0) list.restoreAt(at, y, panel._modelListH())
          else if (list.currentIndex !== at) list.seat(at, "land")
          panel.recordSeat()
        }
        // The row the cursor came back to may still own an open slot. The
        // filter projection dropped its reveal claim; re-derive it against the
        // restored rows so the card, region and bar grow back together. Its
        // resting size is likewise the restored model's, not the trim's: no
        // slot closed on this edge to commit it through the usual path.
        // A fit queued by an intermediate filter query never settles while
        // the restored group is open. Retire it and commit the restored
        // model's size here, then re-arm against that final viewport.
        panel._fitPending = false
        panel._fitGen++
        panel._restoreSeatPending = false
        panel.whenSettled(function() {
          panel._finishModeRestore()
          if (y >= 0) list.restoreAt(at, y, panel._modelListH())
          // The filter left a claim and growth sized for its one-row trim.
          // Clear them before re-arming, or the stale growth makes pursuit
          // seat the restored group at its row top instead of the saved
          // scroll offset.
          // The row's reveal rose while the filter was being cleared, before
          // the stale claim was released. No edge remains to re-latch it, so
          // do it here with the row's final geometry - but only when the
          // restored page actually had a growth claim to begin with.
          const hadClaim = panel._claimListH > 0
          panel._releaseSlotRegion()
          panel._followSlotRow()
          if (hadClaim) panel._latchClaim()
          // The projection cleared the claim with the filter rows. Re-arm it
          // on THIS edge, not a turn later: deferring let the restored slot
          // unfold halfway before the claim appeared, so the region was
          // published from a height the card had never shown and jumped.
          if (!Menu.scopedActive && list.autoRevealIndex < 0)
            list.autoRevealIndex = at
        }, function(row) {
          // The filter's page check already ran in the seat pass above, so
          // only the shared floor and settled-row verdict gates the finish.
          return panel._modeRestoreSettled(row, at, "", false)
        })
      }, 2)
    }

    function onScopedProjectionRevChanged() {
      panel.recomputeRows("reveal", true)
    }

    function onBundleChanged() {
      // Cache-reuse summons reassign the SAME containers, so a rebuild here
      // would burn hundreds of ms re-appending four-digit row counts.
      // Only genuinely new containers (different page objects) rebuild;
      // cursor/scroll reset happens via applyFrameState in onOpenChanged.
      // A new container also invalidates the text metrics: the label and
      // breadcrumb keys it brought are not the ones the maps hold, and a
      // reused summon must keep the warm ones.
      if (Menu.bundle === panel._seenBundle) return
      panel._seenBundle = Menu.bundle
      panel._resetNestedSeat()
      metrics.clearShapeCache()
      panel._quiesceDisarm()
      // Different containers mean a different row set outright, and the
      // metric maps above were just dropped with nothing to glide. A genuine
      // new container is one wholesale swap, so publish it same-turn.
      panel.recomputeRows("rebuild", true)
    }

    // A store change flipped a showIf verdict - reveal/hide animated.
    // The reveal intent arms the add/remove transitions so the row slides
    // out from under its parent instead of popping.
    function onCondRevChanged() {
      panel.scheduleCondReveal()
      panel.seatPastUnavailable()
    }

    // A store mutation can hand focus around (editor adoption, collapse);
    // reassertFocus is idempotent and near-free when focus is already
    // correct, so riding rev keeps the glue exact without polling.
    function onRevChanged() {
      panel.reassertFocus()
      // Any in-flow slot (expandSlot for selects/editors, descSlot for
      // Ctrl+I) must be fully revealed. Delegates handle it when
      // instantiated, but last-row slots may be outside viewport cache
      // when toggled, so ensure it generically here — no per-component code.
      panel._rearmOpenSlot()
      // Expand/collapse rides the store rev: grow for the open dropdown,
      // fall back to the closed measure when it shuts. Idempotent -
      // assigning the settled width notifies nothing.
      metrics.applyDropdownWidth()
    }

    function onOpenChanged() {
      if (Menu.open) {
        // The summon edge, and the only one: this runs on the open itself,
        // before any row set or fit belongs to the new page, which is what
        // makes it the right place to read the height the card is leaving
        // behind.
        panel.beginPageTransition(true)
      panel._resetNestedSeat()
        // A launch from closed wants its first entry. Held for as long as the
        // launch keeps installing, not spent on the first seat: the entry page
        // composes before its dead links and guard verdicts resolve, and the
        // install that puts a missing row back lands above the seat.
        panel._summonSeat = true
        panel.resetSeat()
        // Clear the cursor synchronously on both views. The new row set
        // installs deferred (and a reopen of the same row set does not
        // install at all), so the first frames would otherwise show the
        // outgoing view's stale index - the tail of whatever was open
        // before (Utilities "Close all windows", Main "Help"). Worse,
        // the index diff then carries that stale row across the
        // swap and clamps it to the new tail: parking head here is
        // discarded by the swap that follows. A cleared cursor (-1) holds
        // no bar and takes no lease, and the array swap keeps it cleared, so
        // every frame until the landing seat is empty rather than wrong;
        // the wholesale install below (or the identical-set callLater
        // path) seats the real head. Also drops the list's held highlight
        // geometry, which beginSwap would otherwise latch at the stale
        // tail row for the whole swap window.
        list.releaseHighlightHold()
        list.seat(-1, "land", true)
        grid.currentIndex = -1
        // The model is out of step with the row set, so this is a
        // rebuild by definition, and the page slide begun above is what
        // masks the refill. Asking for row motion here would only mean
        // asking the plan a question it has to decline - a wholesale
        // install replaces the whole set, and gliding a clear-and-refill
        // means fading the whole page in over an empty list.
        //
        // Out of step is a real state here and not only between installs:
        // recomputeRows publishes rowsModel synchronously and the install
        // behind it is deferred, so a close that lands inside that window
        // leaves the row set composed and the model still holding the
        // previous one - and a pending install the close invalidated is
        // never coming.
        //
        // The comparison is the two key SEQUENCES - what the model last
        // wrote against what the row set now says. A plain array publishes
        // neither a row count nor a synchronization flag, so a "did the
        // model change?" question has no property left to ask it with.
        // Two key sequences answer
        // the same question exactly, and stay exact for two row sets of
        // equal length, which a count could not separate.
        // The installed page must also be the frame the summon lands on:
        // a reopen after closing on a pushed page (Utilities) keeps that
        // page's row set installed while the stack has reset to the root,
        // and the key sequences still compare equal — the model last wrote
        // exactly the set still installed. Without this the spawn sizes
        // and paints from the previous page, then resizes to the summoned
        // page when the reset transition publishes it.
        if (panel.keySeq(panel.rowsModel) !== panel._lastSeq
          || !panel.installedPage
          || panel.installedPage.id !== (Menu.frame ? Menu.frame.id : "")) {
          panel.recomputeRows("rebuild")
        }
        // No width snap here: widthTarget's room clamp reads the parent
        // window's width, which at the open edge is still the previous
        // window's — snapping now would clamp to that stale room and
        // dip the card short before the finishing snap in
        // _finishPageTransition settles it once the window has mapped.
        panel.shown = false
        panel._showGateDestH = -1
        showGate.restart()
        searchField.text = ""
        // No seat here, and the reason is the whole of A. recomputeRows above
        // composes rowsModel synchronously but installs it through the
        // deferred _queueRows path, so at this instant the ListView still
        // holds the OUTGOING page's rows. A seat taken now reads the row set
        // it is supposed to seat against one install too early: it measures
        // the previous bundle, and the swap that follows discards the result.
        //
        // That is not theoretical. The summon reached Utilities with the
        // warm view still holding index 3 from the previous page, no seat ran at
        // all, and the cursor was never placed anywhere - it was left where
        // the previous menu left it. Utilities composes 9 rows, a guard takes
        // one to 8, and the view clamps the inherited index to count-1, which
        // is the last row. "Close all windows" was not chosen; it was the
        // residue.
        //
        // The wholesale install already seats once the rows have landed
        // (_installRows), which is the only point at which a seat can be
        // correct. It is not the last word: the launch keeps installing
        // behind itself as dead links and guard verdicts resolve, and
        // _reseatFrameSel answers each of those while _summonSeat is armed.
        // When the summon reuses an identical row set there is no
        // install to wait for, so that case is queued explicitly - but
        // only when no install is in flight and the view already shows
        // these rows. Seating against an outgoing view (or one about to
        // be swapped) parks the cursor on a row that is gone a turn
        // later, and the native adjustment lands it on the tail: the
        // Help-first frame. The install's own landing seats whenever
        // anything is still pending.
        if (panel.keySeq(panel.rowsModel) === panel._lastSeq
          && panel._rowsPending === false
          && panel.keySeq(panel._records) === panel._lastSeq)
          panel.applyFrameState()
        focusCtrl.grabList()
        panel.queueFit()
      } else {
        panel._invalidatePageCallbacks()
        panel._condPending = false
        panel.mode = "list"
        // A place owed to a page that is being closed: the row it names is
        // gone with the page, and the next menu to open has a row set of
        // its own.
        panel._placeIdx = -1
        // A summon that closed before its seat ran leaves the launch armed, and the
        // next thing to read it is a submenu push - which owns a remembered
        // row of its own and must not be dragged to the top by a launch that
        // never landed.
        panel._summonSeat = false
        panel.resetSeat()
        // The close edge of the spawn probe. A summon interrupted before its
        // transition finished never settled, and a half-open window would let
        // the NEXT menu to open measure its first frame against this one's
        // baseline. An interrupted spawn has no verdict to give, so the record
        // goes rather than being reported.
        panel._spawnArmed = false
        panel._spawnPrevH = -1
        panel._spawnLayoutH = -1
        panel._spawnSettledH = -1
      }
    }
  }

  // --- deferred conditional reveals ---
  //
  // A showIf verdict flips the moment the parent option's value commits,
  // which is exactly when its select dropdown starts easing shut. Rows
  // gated by that option would otherwise pop in/out under the still-
  // animating parent. Defer the re-filter until the dropdown settles
  // (Menu.slotClosing - armed synchronously at the collapse choke point
  // before the value commits), then reveal with the usual add/remove
  // transitions.

  property bool _condPending: false

  function scheduleCondReveal() {
    if (!panel._condPending && !Menu.slotClosing) {
      panel.recomputeRows("reveal", true)
      return
    }
    // Dropdown still easing shut: park until the row's slot reports.
    panel._condPending = true
  }

  // Signal-driven instead of 16ms polling: Menu.slotClosing goes up
  // synchronously at collapse and comes down when the row's own slot says
  // its close landed, so the window is that slot's real slotMs + 20 - a
  // tall dropdown holds the re-filter until its own close ends instead of a
  // fixed guess. No blind polling.
  Connections {
    target: Menu
    function onSlotClosingChanged() {
      if (!Menu.slotClosing && panel._condPending && Menu.open) {
        panel._condPending = false
        panel.recomputeRows("reveal", true)
      }
    }
  }

  // Region math: the card is three anchored boxes - outer padding,
  // filter block, gap, then the list region. Nothing is nested inside a
  // positioner, so every gap is structural and symmetric by construction.
  // A page may declare its own ceiling (pickers stay compact); the
  // screen-share default applies otherwise. Follows the CURRENT page so
  // navigation resizes sensibly.
  //
  // Read off Menu.frame directly, not off currentPageId. currentPageId is a
  // cached projection of the same thing, and it only re-evaluates when
  // something reads it - so seating a new stack leaves this whole chain
  // clean and stale, answering from the page that was on screen before. A
  // clean binding is not re-evaluated by reading it, so nothing on the open
  // path could correct it in time: the first fit of a picker open was
  // committed against the previous ceiling and the resulting 542px card was
  // the first painted frame, one frame at a 177px lower top edge before the
  // corrected 365px fit landed. Depending on Menu.frame makes the chain dirty
  // the moment the stack is seated, which is the invalidation the cached
  // projection lacks.
  readonly property int pageMaxHeight: {
    // On a cold first summon the frame and the bundle can land in separate
    // turns: reading only the frame gives no ceiling for that one fit, so a
    // picker that declares a ceiling sizes from the screen share and then
    // snaps down. The bundle's entry page is the page this open is about to
    // show, and is already installed by the time the first fit runs.
    const pg = Menu.pageById(Menu.frame ? Menu.frame.id : "")
      || Menu.pageById(Menu.bundle ? Menu.bundle.entry : "")
    return pg && typeof pg.maxHeight === "number" && pg.maxHeight > 120
      ? Math.round(pg.maxHeight) : 0
  }

  // A page may declare its own ceiling, including one taller than the panel's
  // default. The default still applies to pages that name none.
  readonly property real effMaxHeight: panel.pageMaxHeight > 0
    ? Math.min(panel.pageMaxHeight, panel.hardMaxHeight) : panel.maxHeight

  readonly property real regionChromeH: Ui.chromeHeight(Ui.outerPad, Ui.filterH, Ui.listTopGap)

  readonly property real availListH: Ui.availHeight(panel.effMaxHeight, panel.regionChromeH)

  // The inter-row gap is the LIST's, read rather than assumed: every sum
  // below places the same gap the list places, and a literal in this file
  // would put the region's bottom edge off a row boundary the day a surface
  // spaced its rows differently.
  readonly property real rowSpacing: list.spacing

  // Whole-row sum, and whole-row prefix, both from the shared arithmetic in
  // RowMetrics. The row set is a PARAMETER and not `panel.rowsModel`: the fit
  // path sums a set that is not installed yet, and a question about "how tall
  // is this row set" is asked once or not at all. The grid branch in
  // snappedListH below stays local - it answers about cells, not rows.
  function _sumRowsH(rows, maxRows) {
    return RowMetrics.contentH(rows, maxRows, panel.rowRestHeight, panel.rowSpacing)
  }

  // Live row count, not the cached `gridContentH` binding: inside the install
  // that publishes rowsModel, the derived gridRows binding can still hold the
  // OUTGOING set's count, which made the first fit see 0 rows and drop the
  // card to chrome height for one frame.
  function _gridContentH() {
    return Math.ceil((panel.rowsModel || []).length / Math.max(1, panel.gridCols))
      * panel.gridSide
  }

  function _snappedRowsH(rows, avail, maxRows) {
    const limit = Range.clamp(avail, 0, panel.screenMaxListH)
    return RowMetrics.snappedH(rows, maxRows, limit, panel.screenMaxListH,
      panel.rowRestHeight, panel.rowSpacing)
  }

  // Library page-size cap: at most 10 entries visible at rest on list
  // pages, the rest under the center-lock scrolloff. Keeps long pages
  // compact everywhere instead of filling 70% of the screen. Falls back
  // to the screen share when 10 rows don't fit it. Dropdown growth still
  // reaches the screen ceiling (screenMaxListH below stays uncapped).
  //
  // This is a CEILING, not a target: it is the smaller of what the screen
  // allows and what 10 rows need, so a page whose rows are tall gets fewer
  // and a page that declares its own maxHeight gets fewer still. Nothing in
  // the tree declared one - three undeclared constants did, across the
  // pickers, and the smallest of them silently cost a picker half
  // its rows while making the card shorter than pages showing more.
  // `rowPolicyBound` below reports which of the two is holding the size, so
  // an override is something a reader can see rather than infer.
  readonly property real cappedAvailH: {
    const avail = panel.availListH
    // Grid cards never size from row heights (gridRows * gridSide, see
    // snappedListH/listRegionH and the width rule below), so the row set is
    // not worth summing here even though the sum is now plain arithmetic.
    if (panel.gridMode) return avail
    if (panel.rowsModel.length === 0) return avail
    const total = panel._sumRowsH(panel.rowsModel, 10)
    panel._tenRowH = total
    return Math.min(avail, total)
  }

  // What the ten-row cap asked for on its own, and whether the screen (or a
  // page ceiling above it) is what actually decided the size. Diagnostic, and
  // the honest answer to "why does this page show N rows": below the cap
  // because the rows are tall, or because a page declared a ceiling.
  property real _tenRowH: 0
  readonly property bool rowPolicyBound: panel._tenRowH > 0
    && panel.availListH < panel._tenRowH

  // "Is a slot open, and how tall is the tallest one" - the panel's own
  // signal about in-flow expansion (ctrl+i description, dropdown, inline
  // editor, expandable body). It gates the fit and the sweep, so it must
  // read LIVE geometry and track both directions while a slot eases.
  //
  // It is a ROW height and nothing sizes the region from it: comparing it
  // against listRegionH as though it were one is a category error, because
  // a 218px row is not a 376px region, and that mismatch is why a growth
  // path keyed on it never fired for any page with more than one row. The
  // region's growth has its own quantity, in the one place the card and the
  // viewport read their height (growForSlot, fed by List.revealNeedH), so
  // the two questions stay separate: this one asks whether a slot is open,
  // that one asks whether the window has to move.
  readonly property real expansionNeedH: {
    const kids = list.contentItem.children
    let need = 0
    for (let i = 0; i < kids.length; i++) {
      const d = kids[i]
      if (!(d instanceof Entry)) continue
      if (d.descSlotH <= 0 && d.expandSlotH <= 0) continue
      if (d.height > need) need = d.height
    }
    return need
  }

  // How long a slot-driven resize should take: the claimed row's own slot
  // duration, so the card and the dropdown run at one speed. Read from the
  // list rather than from the panel's own slot walk: the row that owns the
  // claim is the list's business, and a claim on a row that is not the cursor
  // row (a description opened on a row the cursor has since left) still has to
  // be timed correctly.
  //
  // LATCHED, and that is the fix for the collapse running on the wrong clock.
  // The row publishes this only while its slot is open OR closing, and the
  // claim is released the instant the slot starts closing - so by the time the
  // region begins its way back down, the live figure is already 0 and the
  // naive read fell back to the fixed resize duration. Traced: a 120ms slot
  // collapsing over 160ms, the card visibly late. The latch holds the last
  // figure the row published, which is the slot's own duration, and clears
  // when the resize that used it has finished.
  property int _slotMsLatch: 0

  // The resting size is what the fallbacks measure against, so it is
  // re-latched the moment the last slot closes and the live geometry is a
  // slot-inflated height again. On the closing edge only: expansionNeedH
  // changes every frame of an unfold, and writing the same resting value
  // on each of them is a per-frame write that can also land in the middle
  // of a fit's own commit.
  onExpansionNeedHChanged: {
    if (panel.expansionNeedH > 0) return
    Menu.trace("panel.expNeed0", {
      need: panel.expansionNeedH,
      regionH: Math.round(panel.listRegionH * 10) / 10,
      slotRegion: Math.round(panel._slotRegionH * 10) / 10,
      claim: Math.round(panel._claimListH * 10) / 10,
      model: Math.round(panel._modelListH() * 10) / 10,
      resting: Math.round(panel._restingFallbackH() * 10) / 10,
      committed: Math.round(panel._committedListH * 10) / 10
    })
    if (!panel._transitionActive && !panel._heightAnimating && !panel._fitPending) {
      // listRegionH reads the slot region here: the slot is empty but the
      // region has not been released. Latching that value would install the
      // grown size as the resting size and leave an empty band under the last
      // row. The resting size is the model's answer, not the live region.
      panel._committedListH = panel._modelListH()
    }
  }

  // Content height as of the last idle moment (no open/closing slot).
  // Diagnostic only since the per-text estimate cache landed: sizing reads
  // modelContentH because sampled contentHeight extrapolates mid-layout
  // and latches stale on static pages. Kept for probe comparison.

  // Absolute ceiling from the screen (injected by MenuView); the normal
  // resting cap stays maxHeight. Only the growth path may exceed it.
  property real hardMaxHeight: 1200

  readonly property real screenMaxListH: Math.max(availListH,
    hardMaxHeight - panel.regionChromeH)

  // What the layout needs to know about a row, resolved ONCE per install (see
  // projectRows): the sub line it will draw, the widest display a value slot
  // can be asked to hold, and the rest height its own line registers produce.
  //
  // WHY A SIDE MAP AND NOT KEYS ON THE ROW. The rows are Menu's own records,
  // and a layout fact is not a property of a bundle; stamping it onto the
  // record would publish it in `dump` and travel with the page. The map is
  // keyed by uid, which keyedRows has already proven unique across the model,
  // and is rebuilt wholesale on install - so it is bounded by the installed
  // row set, not by a session.
  property var _rowFacts: ({})

  // Resolve every provider answer the layout reads, at the one moment a row set
  // is installed. Heights and widths then measure a projection instead of
  // calling a provider hook in the middle of a measurement - a dispatch that
  // can allocate, run a user surface, or depend on the very geometry being
  // computed.
  function projectRows(rows) {
    const facts = {}
    for (let i = 0; i < rows.length; i++) {
      const it = rows[i]
      if (!it || it.uid === undefined || it.uid === null) continue
      facts[String(it.uid)] = panel._factsFor(it)
    }
    panel._rowFacts = facts
  }

  // One row's layout facts, resolved once per install. The line registers are
  // the row's own: a Latin-only row takes RowGeometry's primary tokens while
  // a row that reaches a fallback face takes its taller pair, so one Arabic
  // label does not inflate every row on the page.
  function _factsFor(it) {
    if (it.type === "separator") {
      const lbl = String(it.label ?? "")
      const lineH = RowGeometry.subHFor(lbl)
      return {
        sub: "",
        widest: "",
        restH: Number(it.sepHeight) > 0 ? Number(it.sepHeight)
          : RowGeometry.restSeparatorFor(lbl !== "", lineH)
      }
    }
    // One provider resolution for both facts (see Menu.rowFactsFor): the
    // install runs per keystroke over the whole projection.
    const f = Menu.rowFactsFor(it)
    const kind = MenuLib.restKind(it, f.sub)
    const labelH = RowGeometry.labelHFor(String(it.label ?? ""))
    const subH = RowGeometry.subHFor(RowGeometry.subSampleFor(it, f.sub))
    return {
      sub: f.sub,
      widest: f.widest,
      restH: RowGeometry.restHFor(kind, labelH, subH)
    }
  }

  // The projection for one row, with a cold fallback for a row no install has
  // seen (a delegate built from a record the panel has not adopted). The
  // fallback is the only path here that asks a provider, and it is not on the
  // install path.
  function rowFacts(itm) {
    if (!itm) return {
      sub: "", widest: "",
      restH: RowGeometry.primaryRestH("line")
    }
    const hit = panel._rowFacts[String(itm.uid)]
    if (hit !== undefined) return hit
    return panel._factsFor(itm)
  }

  // The card's WIDTH rule (see MenuWidth): the page's rows measured through
  // the shaping probes, cached and bounded, with the open-dropdown growth.
  // Heights are RowGeometry's and never consult any of it.
  MenuWidth {
    id: metrics
    host: panel
  }
  // Late-boot icon prewarm. The panel persists from boot across open/close, so
  // its warmer decodes menu glyphs into Qt's shared pixmap cache at THIS
  // window's DPR before the first summon creates any delegates. Menu rows
  // paint at Ui.rowIconW, the same side the consuming Icon uses.
  IconWarmer {
    id: iconWarmer
    side: Ui.rowIconW
  }
  function prewarmIcons(list) { iconWarmer.warm(list) }
  // Content width as the width engine measured it. The card's width binding and
  // the saved frame read this projection; only the engine writes it.
  readonly property real contentW: metrics.contentW

  // Rest height of one row from the MODEL alone - RowGeometry's rule, which
  // the delegate applies to its own lines (desc/expand slots are closed at
  // rest). A row's height is a function of its KIND: a title line, plus the
  // second line the row spends on a sub line or on a theme's swatch strip,
  // plus the row's vertical padding, floored at Ui.rowMinH.
  //
  // Nothing here shapes a string, and that is the point. The estimate used to
  // measure each label and sub through probe Texts and cache the line box by
  // string, because a laid-out line box is not one number per font - "App
  // launcher" renders a pixel taller than "Mg", a fallback face taller still -
  // so the card and the delegate agreed only while both shaped the same text.
  // The line is pinned on both sides now, so there is nothing to measure, no
  // dictionary of strings to bound, and no reason for a height binding to read
  // a probe at all.
  //
  // Delegate-walking is forbidden here: ListView instantiates lazily, so any
  // sum over the created set changes while scrolling, which resized the card
  // on every tick and opened pages half-cut.
  function rowRestHeight(itm) {
    if (!itm) return Ui.rowMinH
    // The height was projected once, when this row set was installed: the
    // estimate reads the projection and never re-classifies (or asks a
    // provider) behind a binding. A separator is projected too, so its
    // breadcrumb and the delegate's sepH stay one number.
    return panel.rowFacts(itm).restH
  }

  // Largest prefix of the MODEL's row heights that fits avail with no
  // entry cut in half. Deterministic per rowsModel: scrolling, delegate
  // creation and search swaps never change it for the same rows.
  // The inter-row gap is the list's own, read through rowSpacing above.
  function snappedListH(avail, maxRows) {
    const limit = Range.clamp(avail, 0, panel.screenMaxListH)
    if (panel.gridMode) {
      if (panel.gridSide <= 0 || panel.rowsModel.length === 0) return 0
      if (panel.gridSide > limit)
        return Math.min(panel.gridSide, panel.screenMaxListH)
      return Math.min(Math.floor(limit / panel.gridSide) * panel.gridSide,
        Math.min(panel._gridContentH(), panel.screenMaxListH))
    }
    if (panel.rowsModel.length === 0) return 0
    return panel._snappedRowsH(panel.rowsModel, limit, maxRows)
  }

  // Full model content height - the resting "everything in one shot"
  // size. Replaces the stale contentHeight sampling as the region base.
  // The inter-row gap is the list's own spacing, which is not part of
  // delegate height but counts toward contentHeight.
  function modelContentH() {
    // The whole set, whatever its size: a row height is RowGeometry's
    // arithmetic on the row's kind, so a four-digit page costs a walk and no
    // shaping. The head-sample extrapolation this used to carry existed only
    // to keep per-string measurement off a giant page.
    return panel._sumRowsH(panel.rowsModel || [], 0)
  }

  readonly property real listRegionH: {
    if (panel.gridMode) {
      if (panel.rowsModel.length === 0) return Math.min(Ui.emptyMinH, panel.cappedAvailH)
      // The same hold the list branch has: while a fit is pending the card
      // must keep the size already on screen. Without it a grid search reads
      // gridContentH from the OUTGOING row set for one frame, jumps to that
      // height, then tweens back to the results' real size.
      if (panel._fitPending || panel.exactListH < 0) {
        const onScreen = panel._currentListH()
        const fallback = onScreen > 0 ? onScreen : panel._restingFallbackH()
        return Math.min(fallback, panel.screenMaxListH)
      }
      return Math.min(panel._gridContentH(), panel.snappedListH(panel.availListH))
    }
    const avail = panel.cappedAvailH
    if (panel.rowsModel.length === 0) return Math.min(Ui.emptyMinH, avail)
    if (panel._fitPending || panel.exactListH < 0) {
      // A fit in flight must show the size that is ALREADY on screen, not a
      // size re-derived from the row set that is arriving. Re-deriving is
      // wrong in one direction only, which is why this read as a filter-only
      // bug: _restingFallbackH answers from the committed height when there
      // is one, and a committed height is the size on screen, so a SHRINK
      // coincidentally got the right number. An EXPAND has no such accident
      // - the committed height is the old, smaller one - so the fallback
      // became the new, larger model height, the card jumped straight to it,
      // and the tween that followed then eased from the stale _animatedListH
      // to the height the card was already at. A resize that jumps, cancels
      // itself out and restarts, on every filter keystroke that grew the card.
      //
      // So the size on screen wins outright while a fit is pending. The
      // measured fit lands a turn or two later and the tween that follows it
      // carries the card across from here, which is the motion the whole
      // height chain exists to produce.
      const onScreen = panel._currentListH()
      const fallback = onScreen > 0 ? onScreen : panel._restingFallbackH()
      return Math.min(fallback, panel.screenMaxListH)
    }
    if (list.count === 0) return Math.min(Ui.emptyMinH, avail)
    // The resting region: the list's own size with nothing open. An open
    // slot does NOT change it - growth is a separate term applied where
    // the card and the viewport read their height (growForSlot), so a slot
    // can never reach the fitted size the next page transition or restore
    // measures against, and a slot that opened mid-transition cannot leave
    // a dropdown's height latched in exactListH.
    return Math.min(panel.exactListH, panel.screenMaxListH)
  }

  // Growth for an open slot. NOT a binding: it reads list.revealNeedH and
  // list.contentY, and the result feeds this panel's height - so as a binding
  // it would close a loop through the viewport and Qt would drop the value
  // (the live shell logged 70,000 binding loops that way). Called imperatively
  // by _latchClaim, which writes the result into the plain _claimListH the
  // height chain reads. A plain property written from a change handler cannot
  // be part of a binding cycle, which is the whole reason the arithmetic is
  // here and not in the list.
  //
  // `base` is the region the card is already showing. The claim is the row's
  // destination bottom in content coordinates, so the shortfall is measured
  // against where the content actually sits:
  //
  // need <= base the row is already inside the region; the dropdown is
  // revealed by the rows below it sliding down. No resize.
  // need > base the region grows by exactly the shortfall.
  //
  // Past the screen ceiling the region stops and screenMaxListH is how far it
  // may go; growForSlot refuses anything past that, so the list scrolls the
  // dropdown instead.
  function growForSlot(base) {
    // A grid page is not a column of rows: its slots are cells, and the card
    // is sized by the grid's own geometry, so the column rule does not apply.
    if (panel.gridMode) return base
    return SlotGrowth.regionForSlot(list, base, panel.screenMaxListH)
  }

  // Size animations stay disabled until the opening layout has fully
  // settled - otherwise the first real sizing catches the Behavior and
  // the card visibly grows on every summon (gap geometry rendering
  // mid-flight). Re-armed per open via onOpenChanged + showGate.
  //
  // The gate opens on the card's own terminal edge, not on a duration:
  // the first fit of an open arms a definite destination height
  // (_heightTargetH, written by _startHeightTransition in both its snap
  // and tween branches) and the gate releases when the live card height
  // reaches it (within half a pixel - the PowerMenu settle tolerance).
  // Before any fit arms a target the height already equals the live
  // binding's answer (the summon is born at the model height), so the
  // armed-target condition is what stands the gate down until the
  // opening fit has actually landed; a fit still pending likewise
  // stands it down. The edges are read on the changes that can complete
  // the agreement: height (the tween landing, or the snap write),
  // _heightTargetH (a same-height reopen arms the target with no height
  // change at all) and _fitPending (the fit resolving). One Connections
  // block, because the root trace handler below already owns a direct
  // onHeightChanged.
  property bool shown: false
  property bool _everShown: false

  // The height the armed fit is heading for, in card terms: the height
  // binding's own expression with the target substituted for the live
  // (possibly tweening) region. With no target armed it falls back to
  // the live region, which _releaseShowGate refuses to read.
  readonly property real _showDestH: Math.min(panel.regionChromeH
    + (panel._heightTargetH >= 0 ? panel._heightTargetH : panel.renderedListH),
    panel.hardMaxHeight)

  // The destination the gate last saw at a terminal height. A summon
  // publishes the root page before the target page, so the first terminal
  // height is the root page's: releasing there opens the gate while the
  // target publish is still owed, and its fit then tweens the card from
  // the root height — the spawn resizes instead of arriving at its own
  // size (the width twin of this artifact is held in _syncWidth). The
  // gate therefore releases only when the destination survives a
  // coalesced recheck unchanged: a second publish moves it, records the
  // new destination, and rechecks again; the final publish's height is
  // the first destination that survives.
  property real _showGateDestH: -1

  function _releaseShowGate() {
    if (panel.shown || !Menu.open) return
    if (panel._fitPending || panel._heightTargetH < 0) return
    if (Math.abs(panel.height - panel._showDestH) >= 0.5) return
    if (panel._showGateDestH !== panel._showDestH) {
      panel._showGateDestH = panel._showDestH
      Qt.callLater(() => panel._releaseShowGate())
      return
    }
    panel.shown = true
    panel._everShown = true
    showGate.stop()
  }

  Connections {
    target: panel

    function onHeightChanged() { panel._releaseShowGate() }
    function on_HeightTargetHChanged() { panel._releaseShowGate() }
    function on_FitPendingChanged() { panel._releaseShowGate() }
  }

  // Bounded fallback for an open that never arms a fit target at all -
  // the row set never resolves one, so no terminal edge exists to read.
  // The live edge above is the normal release and stops this timer; the
  // guards stand it down while a fit is pending or a target is armed
  // (then the edge, not the clock, owns the release - the PanelCard
  // showGate's condition). A closed menu never opens its gate here.
  Timer {
    id: showGate

    interval: Ui.resizeMs + Ui.fastMs

    onTriggered: {
      if (!Menu.open || panel.shown) return
      if (panel._fitPending || panel._heightTargetH >= 0) return
      panel._summonSpawnPending = false
      panel.shown = true
      panel._everShown = true
    }
  }

  // A close driven resize rides the slot's own pace. resizeMs spans about two
  // slot folds, and a Behavior clone keeps the template's duration, so both
  // would hold the card in a resize past the fold. The width is tweened
  // explicitly instead, the same way the card height is.
  property real _widthNow: Ui.defWidth
  NumberAnimation {
    id: widthAnim

    target: panel
    property: "_widthNow"
    easing.type: Easing.OutCubic
  }
  function _syncWidth() {
    // While closed the width rule only sees teardown state (an emptied
    // row set measures 0, the floor answers 250): following it would
    // drag _widthNow away from the last page's width, and the next
    // summon would spawn at that residue and resize from it. The width
    // settles at transition finishes; while closed it stands.
    if (!Menu.open) return
    const target = panel.widthTarget
    if (Math.abs(target - panel._widthNow) < 0.5) return
    // Mid page-transition the width never moves per publish: a summon
    // publishes the root page before the target page, and following each
    // publish (tweened or snapped) shrinks the card to the root measure
    // and back — the correct -> shorter -> correct cycle on every
    // summon, with copy eliding at the short width. Height sits out
    // transitions the same way (held in beginPageTransition, one tween
    // at the finish); width mirrors it: frozen through every publish of
    // the transition, then settled once at _finishPageTransition —
    // snapped there for a summon (born at the summoned measure, no
    // tween across the opening fade), tweened alongside the height for
    // a navigation.
    if (panel._transitionActive) {
      widthAnim.stop()
      // A summon spawn snaps width at its target page's publish only:
      // the root publish that precedes it measures a different page, and
      // snapping there (then again at the target) is the expand-after-
      // shrink cycle. installedPage is the frame recomputeRows just
      // published, so equality with Menu.frame names the target publish.
      if (panel._summonSpawnPending && panel.contentW > 0
        && panel.installedPage && Menu.frame
        && panel.installedPage.id === Menu.frame.id)
        panel._widthNow = target
      return
    }
    const animated = MotionPolicy.enabled
      && (panel.shown || panel.searching || panel.scopedSearching)
    // A shrink with a live slot duration latch is a close driven resize: it
    // lands with the fold. An open or an unrelated resize keeps the normal
    // pace; those edges have no latch to read.
    const slotPace = panel._slotMsLatch > 0 ? panel._slotMsLatch
      : (list.revealSlotMs > 0 ? list.revealSlotMs : 0)
    const pace = target < panel._widthNow && slotPace > 0
      ? Math.max(Ui.fastMs, slotPace) : Ui.resizeMs
    widthAnim.stop()
    if (animated) {
      widthAnim.from = panel._widthNow
      widthAnim.to = target
      widthAnim.duration = pace
      Menu.trace("panel.widthArm", {
        from: Math.round(widthAnim.from * 10) / 10,
        to: Math.round(target * 10) / 10, ms: pace,
        closing: Menu.slotClosing, latch: panel._slotMsLatch
      })
      widthAnim.restart()
    } else {
      panel._widthNow = target
    }
  }

  // The card is between two widths. The rows read this to reveal their copy
  // along with the growth instead of eliding it away and snapping it back
  // (see Entry.textReveal). This is the explicit width tween above, not a
  // declared Behavior clone (whose `running` never sees a target, Glide.qml):
  // `widthAnim` is restarted by _syncWidth, so its running state IS the glide.
  // Reading it live keeps the verdict from outliving the motion: a row whose
  // copy already fits rests at reveal 1 either way. A cold frame has nothing
  // to unveil from and a snapped width has no glide to unveil against, so
  // both are excluded here.
  readonly property bool widthSettling: panel.shown
    && MotionPolicy.enabled && widthAnim.running

  // No Behavior on height: the slot-driven region is written straight from
  // the row's own unfold in _followSlotRow, and the card reads the SAME number
  // as the viewport (they are one box). A Behavior here would ease the card a
  // second time on top of the row's motion, so the card would lag the viewport
  // and the gap between them is exactly what clips the last row. Page
  // transitions and fits keep their own tween (heightAnim ->
  // _animatedListH), which renderedListH already prefers.
  //
  // The show gate still applies: before the opening layout settles, a real
  // size change must not animate (the card would visibly resize on summon).

  // The height the row set on screen implies, before any delegate of it has
  // been measured, or -1 when the question does not apply. One rule with two
  // situations, and they are the same rule: a transition with nothing to hold
  // asks the model, and so does a fit with nothing to hold. A summon is the
  // first - there is no card on screen to read a size off, so holding the
  // previous menu's box is what made a short menu paint a long menu's height
  // through the open fade and then snap. A navigation out of a row-less page
  // is the second. A navigation that HAS a height to glide from is never
  // asked: the hold outranks this in the chains below.
  //
  // The ten-row cap and the whole-row snap are the fit's own resting-page
  // arithmetic (see _modelListH); the only difference is that this reads no
  // delegate, so it can answer from inside a height binding. Both chains read
  // it, so the card and the viewport cannot disagree about the size the card
  // is being created at.
  //
  // A live slot and a height tween in flight outrank it: a dropdown opened
  // inside the opening window, and a search keystroke landing there, are
  // user-driven sizes.
  readonly property real modelListH: {
    // A query's provisional answer is never the row set's size: the results
    // are installed a turn later, so the outgoing rows would size the card
    // for one frame. The fit after the install owns that resize.
    if (panel.searching || panel.scopedSearching) return -1
    if (panel._heightAnimating || panel._slotRegionH > 0) return -1
    // The measured fit owns the card from the moment it lands, and it keeps
    // owning it while the NEXT fit is in flight. A committed fit is the size
    // on screen, so a pending measurement only has to be waited out: the hold
    // further down reads it (as does listRegionH's on-screen branch, which is
    // what this answer outranks) and the tween that follows carries the card
    // across from there.
    //
    // The `_fitPending` half of this test answered for a keystroke instead. A
    // row set changed, queueFit armed, and exactListH still carried the
    // PREVIOUS row set's measurement, so the provisional height below stood in
    // for a measurement that had not arrived: the card jumped straight to it,
    // and _startHeightTransition then eased from the remembered size to a
    // height the card was already at. That is the whole visible shape of a
    // filter tick - the pre-keystroke size, then the glide to the results -
    // and it repeats on every keystroke that changes the row count.
    if (panel.exactListH >= 0) return -1
    if (panel.rowsModel.length === 0) return -1
    // A HOLD owns the card whenever there is one. This is the same test both
    // height chains run before they ask, and it is the whole condition: a
    // transition that latched a visible height glides from it, and a model
    // answer that outranked the hold would put the card at its destination
    // before the tween started - the card jumps, the tween then eases from
    // the old height to the height it is already at, and the motion reads as
    // a jump that cancels itself out and restarts.
    //
    // So the model answers exactly when a hold does NOT exist and nothing has
    // been measured for this surface yet, which is two real cases and no
    // others:
    //
    // a summon, which has no card on screen to read a size off and latches
    // nothing (beginPageTransition) - there the model is the only size
    // there is;
    //
    // a navigation whose source page had no rows to hold, where the hold
    // is zero and the destination is the only answer available.
    //
    // Both arrive with exactListH below zero, which is what the test above
    // reads: a summon clears it on the close edge (_invalidatePageCallbacks)
    // and a row-less source clears it when its own empty fit resolves, so the
    // two tests above say the same thing as this one and neither can admit a
    // keystroke into the model.
    //
    // Grid needs no exemption of its own: it asks through this same path, and
    // a grid entry page is routinely the first thing a summon shows.
    if ((panel._transitionActive || panel._heightAnimating)
      && panel._animatedListH > 0) return -1
    // A COMMITTED size is a hold too, and this is the one the tests above miss.
    // `exactListH` is the fit latch, and a fit that could not be measured drops
    // it to -1 while the card is still standing at the last committed height:
    // `tryFit`'s unmeasurable branch does exactly that on every keystroke of
    // a filter whose rows glide in, and an empty row set does it in queueFit.
    // So `-1` on the latch is not "this surface has no size", it is "this
    // surface has no MEASUREMENT", and the two are different questions.
    //
    // The cost of reading it as the first one is the whole visible artifact: the
    // card is showing _committedListH, `renderedListH` reads this answer above
    // listRegionH - whose pending branch is holding that same size on purpose -
    // and the card is at the provisional height a turn before the tween that
    // owns it starts. _startHeightTransition then reads _currentListH, which
    // knows only the committed vocabulary, so the tween eases from the size the
    // card has just left: the card jumps to the target, springs back, and glides
    // to the target again. Measured on a backspace in the scoped filter, which
    // glides its rows on every keystroke: 212 -> 511 in one turn, then 293 ->
    // 358 -> 408 -> 511, a 300px jump and a full re-glide to the height it was
    // already at. A keystroke that NARROWS the row set shows one clean glide,
    // which is why it reads as a delete-only defect: narrowing lands a fit, and
    // a landed fit outranks this answer on its own.
    //
    // Both holds are the ones _currentListH reads, in its order, so the two
    // chains cannot disagree about what the card is showing. The summon and the
    // row-less navigation are untouched: neither commits a height, so both
    // still reach the model, which is the only size they have.
    if (panel._claimListH > 0 || panel._committedListH > 0) return -1
    const provisional = panel.snappedListH(panel.availListH, 10)
    return provisional > 0 ? provisional : -1
  }

  // The single clock for a slot-driven card: the row's own unfold. The row
  // publishes a new height each frame of its slot animation; the region is
  // simply that height, clamped to the resting region and the screen ceiling.
  // - The floor keeps a still-short slot from shrinking the card. A row with a
  // slot that FITS the resting region never crosses it, so the list scrolls
  // instead - growForSlot's decision is carried by the claim guard below.
  // - The ceiling keeps a row taller than the screen from growing the card
  // past it; growForSlot refuses those and hands the rest to the list.
  // - A fold keeps following its live height until the row reaches rest, then
  // the region is released - there is no second tween to hand off to.
  function _followSlotRow() {
    if (panel._resultReveal) return
    if (panel._modeRestoreFitOwned) return
    // The folding row, not the row under the cursor: a step taken mid-close
    // moves the cursor, but the card still has to follow the row that folds.
    const row = panel._closePageMode && panel._closeRow
      ? panel._closeRow : list.currentItem
    const live = row && row.height > row.restHeight + 0.5 ? row.height : -1
    const claimed = panel._claimListH > 0 || Menu.slotClosing
      || panel._nestedSeatPending || panel._trackingCloseSeat || panel._closePageMode
    // No claim and no fold in flight: the region is clear and the list
    // scrolls. Only the region is cleared here. The CLAIM belongs to
    // _latchClaim's revealNeedH lifecycle - clearing it from a row-height
    // handler (the row is still at rest on the first frames of an unfold)
    // hides the growth for the whole animation and lands the card in one
    // frame when the claim reappears at the end of the pursuit.
    // A close latch alone is not a growth claim. If the claim was already
    // released, following the closing row's live height here would latch a
    // region sized to the OUTGOING fit - a height no row in the new projection
    // owns. Only an armed claim may grow the card through the region.
    // A slot that will need growth must start following the row's live
    // height on the FIRST unfold frame. Waiting for the claim to latch reads
    // a snapshot taken after the row has already grown, which lands the card
    // at that snapshot in one frame. growForSlot is the same verdict the
    // claim uses, read here without waiting for the claim's edge.
    // A live slot height already above the row's rest height is the verdict:
    // the region below floors out at the resting base when a slot fits, so
    // following it costs nothing, and it starts on the first unfold frame
    // instead of waiting for growForSlot's settled geometry.
    // During a filter install the outgoing delegate can keep folding after
    // rowsModel already names the new projection. Its height cannot drive
    // this projection's region, even if it still occupies the same index.
    const projected = list.currentIndex >= 0
      ? panel.rowsModel[list.currentIndex] : null
    const filterSlot = !panel.searching && !panel.scopedSearching
      || (!!row && (row.expanded === true || row.infoOpen === true))
    const needsGrowth = live > 0 && !Menu.slotClosing
      && row.itm === projected && filterSlot
    if (panel._restoreSlotStartH >= 0 && !needsGrowth) return
    if ((!claimed || panel._claimListH <= 0) && !needsGrowth) {
      const from = panel._slotRegionH
      const base = panel._restingFallbackH()
      panel._slotRegionH = -1
      // A close releases the claim in the turn the slot starts folding, while
      // the row is still tall. The region alone cannot carry that shrink: it
      // is gone now, so the card would fall from the grown height to rest in
      // one frame. Hand the height it was showing to the card's own single
      // tween, which lands on the resting region with intermediate frames.
      // One clock and one writer (_animatedListH); no second tween or retry.
      if (from > base + 0.5 && !panel._heightAnimating
        && !panel._transitionActive && panel.shown && MotionPolicy.enabled)
        panel._startHeightTransition(base, -1, from)
      return
    }
    // During a result handoff the filter's old one-row latch can still be the
    // resting answer when the group's claim arms, so the region would drop to
    // the trimmed height for a frame before the group unfolds. The page fit
    // that the handoff is revealing is the real base on that edge.
    const base = panel._restoreSlotStartH >= 0
      ? panel._restoreSlotStartH
      : (panel._handoffReveal && panel._animatedListH > 0
        ? panel._animatedListH : panel._restingFallbackH())
    // The group's claim is the handoff's landing: from here on the normal
    // resting base applies and the reveal flag can retire.
    if (panel._claimListH > 0) panel._handoffReveal = false
    // The claim arms a tick before the row's first slot step. The row is
    // still at its rest height on that edge, so there is no live height to
    // follow - but clearing the region there let the height chain fall
    // through to the full claim and flashed the card to the dropdown's
    // destination for one frame before the first step brought it back.
    // Holding the resting region across the gap keeps the card where it is
    // until the slot actually grows; from then on it follows the live row.
    panel._slotRegionH = live > 0
      ? Math.max(base, Math.min(live, panel.screenMaxListH)) : base
  }

  readonly property real layoutListH: {
    if (panel._resultReveal) return panel.renderedListH
    // The page transition's own tween outranks the slot region, and outranks
    // the model too: navigation is the bigger motion and it owns the card for
    // its duration, gliding from the height the user can see.
    if ((panel._transitionActive || panel._heightAnimating)
      && panel._animatedListH > 0) return panel._animatedListH
    if (panel._slotRegionH > 0) return panel._slotRegionH
    // After the hold, never before it. A navigation that reached the model
    // answer first jumped straight to the destination and then animated to
    // where it already was; modelListH's own guard refuses to answer while a
    // hold exists, so the order here is the second half of that one rule.
    if (panel.modelListH > 0) return panel.modelListH
    // The viewport and the card are the same box, so they must agree on
    // the list height at ALL times - not merely once the fit settles.
    // Anything the viewport shows below the card's own height is drawn
    // where the card clips it, and anything the card shows above the
    // viewport is never drawn at all.
    //
    // They disagree for the whole of a height tween if the viewport keeps
    // reading listRegionH: the card follows `_animatedListH` while
    // listRegionH is still the previously committed fit. Measured on a
    // reveal, the gap reached a full row (49px) and GREW from zero, which
    // pushed the LAST row clean outside the viewport - it slid away,
    // vanished for the duration, and popped back when the fit landed. The
    // last row is the one that shows it because the bottom of the list is
    // where the two heights part company. Mirrors renderedListH, which is
    // the value the card itself is using.
    return panel._claimListH > 0 ? panel._claimListH : panel.listRegionH
  }

  readonly property real renderedListH: {
    const reveal = panel._resultReveal
    if (reveal) {
      if (!reveal.row) return reveal.restH ?? reveal.fromH
      const target = Range.clamp(reveal.row.height, reveal.restH, panel.screenMaxListH)
      return reveal.fromH + (target - reveal.fromH) * panel._resultRevealProgress
    }
    if ((panel._transitionActive || panel._heightAnimating)
      && panel._animatedListH > 0) return panel._animatedListH
    if (panel._slotRegionH > 0) return panel._slotRegionH
    if (panel.modelListH > 0) return panel.modelListH
    return panel.listRegionH
  }

  // --- slot-driven region ---
  //
  // The card and the viewport are the same box, so they have to move as one.
  // Both read this one number. A mode clear arms it at the outgoing card's
  // height so a restored slot has a floor to unfold from; from the first grow
  // frame on, _followSlotRow is the only writer and drives it straight from
  // the row's own unfold. There is no second animation for the card, so there
  // is no handoff between two clocks at the end of an unfold.
  //
  // -1 means "no slot is driving the region", which is every page transition,
  // fit and resting state: those keep their own machinery (_animatedListH,
  // heightAnim) and fall through to the base.
  property real _slotRegionH: -1

  // A live slot owns the card's size from its first frame. A fit tween still
  // in flight keeps its own destination and hands over at its end, jumping
  // from that destination to the region. Yield at the moment the region is
  // published, while both still agree, so the one derived chain follows the
  // row's live geometry. Called by both region writers.
  function _yieldFitToRegion() {
    if (panel._modeRestoreFitOwned) return
    if (panel._slotRegionH <= 0 || !panel._heightAnimating
      || panel._transitionActive || Menu.slotClosing) return
    panel._heightAnimating = false
    panel._animatedListH = -1
    panel._heightTargetH = -1
    heightAnim.stop()
  }
  // The region the claim asks for, LATCHED. A plain property, written
  // imperatively by _latchClaim. It is the scroll/region SPLIT decision for
  // the list and the gate for a card growth; the card's actual height is the
  // row's live height (_slotRegionH), not this target. Two rules earn that:
  //
  // - It must not be a binding. The claim comes from the list and the result
  // becomes this panel's height, so a binding would close the loop
  // height -> claim -> height. A plain property written from a change
  // handler sits outside the binding graph entirely.
  // - It must not be a per-frame re-read either. The claim is constant for
  // the whole unfold (that is the library's contract), so re-reading it on
  // a timer would buy nothing and would make the tween's own writes look
  // like inputs.
  property real _claimListH: -1

  property real traceCardW: panel.width
  onTraceCardWChanged: if (Menu.traceEnabled) Menu.trace("panel.cardW", {
    w: Math.round(traceCardW * 10) / 10,
    content: Math.round(panel.contentW * 10) / 10,
    settling: panel.widthSettling,
    searching: panel.searching
  })

  property real traceCardH: panel.height
  onTraceCardHChanged: if (Menu.traceEnabled) Menu.trace("panel.cardH", {
    h: Math.round(panel.height * 10) / 10,
    listH: Math.round(panel.listRegionH * 10) / 10,
    committed: Math.round(panel._committedListH * 10) / 10,
    claim: Math.round(panel._claimListH * 10) / 10,
    region: Math.round(panel._slotRegionH * 10) / 10,
    animating: panel._heightAnimating,
    transition: panel._transitionActive,
    fit: panel._fitPending
  })

  property real traceRegionH: panel._slotRegionH
  onTraceRegionHChanged: if (Menu.traceEnabled) Menu.trace("panel.regionV", {
    h: Math.round(traceRegionH * 10) / 10,
    claim: Math.round(panel._claimListH * 10) / 10
  })

  // Re-read the claim. Every caller is an EVENT, never a frame: the claim
  // appearing, moving or going away, the duration changing, and a seat landing
  // (the scroll branch moves the content, which moves where the claim lands
  // relative to the viewport). The card itself does not need this turn - it
  // follows the row's live height frame by frame through _followSlotRow.
  function _latchClaim() {
    const current = list.currentItem
    if ((panel.searching || panel.scopedSearching) && current
      && (current.itm !== panel.rowsModel[list.currentIndex]
        || (!current.expanded && !current.infoOpen))) {
      panel._releaseSlotRegion()
      return
    }
    // Latch the slot's own duration while the row is publishing it. The claim
    // goes live a tick BEFORE the row reports a duration - Entry raises
    // `expanded` on the keystroke, and the slot's `open` binding (and with it
    // slotMotionMs) has not propagated yet - so the first arm may run at the
    // fallback pace rather than the slot's own. That is the prompt one: the
    // growth starts with the unfold instead of after it, and the recorded
    // figure still gives the collapse and the pursuit seat the true pace.
    //
    // MONOTONIC, for the same reason Entry's own latch is: a duration can only
    // be measured upwards, and the only thing that makes the live figure
    // smaller is the dropdown's content going away - which happens one tick
    // into a close, exactly when the collapse needs the number. Taking the
    // latest figure instead of the largest armed the open at 200ms and its
    // collapse at 120ms, the two directions of one motion on two clocks.
    const live = list.revealSlotMs
    if (live > panel._slotMsLatch) panel._slotMsLatch = live
    const base = panel._resultReveal && panel._resultReveal.row
      ? panel._resultReveal.restH
      : (panel._restoreSlotStartH >= 0 ? panel._restoreSlotStartH : panel._restingFallbackH())
    let want = panel.growForSlot(base)
    // A nested restore holds the reveal claim clear, which makes growForSlot
    // answer "fits" while the parent's slot is still folding. The row itself
    // still publishes its live height on every step; use that so the card's
    // claim follows the fold down instead of being released and re-armed
    // after the seat lands.
    if (want <= base + 0.5 && panel._nestedSlotLive()) {
      const row = list.currentItem
      if (row && row.height > row.restHeight + 0.5) want = row.height
    }
    // Latch a GROWTH or nothing, never the resting size. growForSlot answers
    // "what would the region be", which with no claim is simply the base - and
    // latching that made the latch a second, staler copy of the region: it
    // then outranked listRegionH in the height chain, so every later fit,
    // filter keystroke or page change was computed and then ignored, and the
    // card kept the size it had. The latch means "a slot is driving the
    // region", and only a real growth says so.
    const grown = want > base + 0.5 ? want : -1
    // An unchanged target still needs its list-side copy refreshed: the claim
    // is content-space, so a seat that does not change the target can change
    // whether the region is short of it. The card itself needs no second
    // write - its region follows the row's live height, independent of pace.
    if (grown > 0 && Math.abs(grown - panel._claimListH) < 0.5) {
      // Unchanged, but the list's copy of the target still has to track the
      // scroll offset: the claim is content-space, so a seat that does not
      // change the target can still change whether the region is short of it.
      list.growthH = panel._claimListH
      // A slot opened in the same chain can find the region released while
      // the claim this size already stands; re-derive it from the live row.
      panel._followSlotRow()
      return
    }
    if (grown < 0 && panel._claimListH < 0 && panel._slotRegionH < 0) {
      list.growthH = -1
      return
    }
    // A slot is still open: never release an established growth mid-unfold.
    // Re-evaluating against the now-grown region can report "fits now",
    // which would drop _slotRegionH to -1 and flash/crop the window.
    // But a claim that has settled to a SMALLER value (a transient huge
    // claim from a mid-layout delegate) must not be trapped: keeping it
    // leaves the card grown to a height nothing fills. Release in that case.
    if (grown < 0 && panel._claimListH > 0 && list.revealNeedH > 0
        && !Menu.slotClosing
        && list.revealNeedH >= panel._claimListH - 0.5) {
      list.growthH = panel._claimListH
      return
    }
    // The card height reads BOTH the claim and the region. Publishing the
    // claim first left a frame with a grown claim and a stale -1 region: the
    // card jumped to the claim's destination, then dropped to the resting
    // region when _followSlotRow caught up, then grew back - the one-frame
    // jump on a deep landing. Publish the region the row is actually showing
    // before the claim goes live so the pair never disagrees.
    if (grown > 0 && !panel._resultReveal) {
      const currentRow = list.currentItem
      const liveH = currentRow && currentRow.height > currentRow.restHeight + 0.5
        ? currentRow.height : -1
      if (liveH > 0)
        panel._slotRegionH = Math.max(base, Math.min(liveH, panel.screenMaxListH))
      else if (panel._slotRegionH < 0)
        panel._slotRegionH = base
      panel._yieldFitToRegion()
    }
    panel._claimListH = grown
    list.growthH = grown
    panel._followSlotRow()
  }

  // A nested child's slot feeds its height into the page row frame by frame,
  // so the row's live height already includes it; no special case is needed
  // in _followSlotRow, only in the grow decision above when the claim is held
  // clear by a nested restore.
  function _nestedSlotLive() {
    const row = list.currentItem
    return !!(row && row.nestedSlotLive === true)
  }

  // Hand the size back to the ordinary chain. Navigation, close and a row that
  // no longer has a live slot are the callers: all abandon the row the claim
  // was about, and none wants a stale region outranking the height chain.
  function _releaseSlotRegion() {
    panel._claimListH = -1
    panel._slotRegionH = -1
    panel._slotMsLatch = 0
    // The region stops owning the reveal the moment it lets go of the claim,
    // and the list has to hear that from here rather than infer it from its
    // own height: on a page where this panel REFUSES the growth (a dropdown
    // taller than the screen) the height never reaches the claim, and a
    // height-based test on the list's side would keep yielding to a region
    // that is not growing and never reveal the row at all.
    list.growthH = -1
  }

  Connections {
    target: panel.listView

    // The claim says WHETHER the region grows and how far the list still owes;
    // the row's own height change (connected below) says HOW FAR IT HAS GROWN.
    // The resting base is read inside the handler rather than watched, because
    // it is derived from the row set and a fit landing under an open slot must
    // not disturb the claim (the fit is held while a slot is open - see tryFit).
    function onRevealNeedHChanged() { panel._latchClaim() }
    function onRevealSlotMsChanged() { panel._latchClaim() }
  }

  // Content decides the width: the widest row this page shows, plus
  // whatever that row reserves on the right (see recalcWidth) - the
  // title and the sub line at rest, the open dropdown's entries while
  // one is expanded (see MenuWidth.applyDropdownWidth).
  //
  // One floor, and a small one: never narrower than Ui.cardMinW, so a
  // page of six short submenus opens as a card rather than a strip. It
  // is also what an unmeasured card answers with, since with nothing
  // shaped yet there is no content to size to.
  //
  // The outer clamp is the viewport, not a sizing rule: a card is
  // centered on the screen and must not run off either edge.
  readonly property real widthTarget: {
    // A grid page has no label to shape and its columns come from this width.
    // The host width is itself derived from the card, so clamping against it
    // on a cold boot yielded 250 -> 4 columns -> a 732px fit, then 420 ->
    // 8 columns -> 709px a few frames later. The grid's width is fixed.
    if (panel.gridMode) return Ui.defWidth
    // The host has no width until its first layout. A zero-width host is
    // not room for a card: clamping against `0 - 64` yields a negative card
    // width. Use the default card width as the room until the host has one.
    const room = parent && parent.width > 0 ? parent.width - 64 : Ui.defWidth
    return Math.min(Math.max(panel.contentW, Ui.cardMinW), room)
  }
  onWidthTargetChanged: panel._syncWidth()
  width: panel._widthNow

  // The footer must stay inside the card: the list ceiling accounts for
  // the outer padding too, or the total overshoots and the hints slide
  // past the window edge. The cap is hardMaxHeight so the growth path
  // can actually reach its ceiling; resting pages stay under maxHeight
  // via the region base.
  height: Math.min(panel.regionChromeH + panel.renderedListH, panel.hardMaxHeight)

  // --- spawn probe ---
  //
  // Whether a summoned card is born at its own size or arrives wearing the
  // previous menu's box. That question had exactly one answer before, and it
  // was a human watching a fade: the card was right or it visibly resized
  // under the scrim, and nothing in the tree could say which. This is the
  // number, so a regression is a value rather than an impression.
  //
  // The window of interest is the frames between `Menu.open` and the fit that
  // measures the delegates - the same window the show gate exists for, and
  // the one a spawn that remembers its predecessor spends painting the old
  // size. What must hold is that the first laid-out frame already carries the
  // summoned row set's height.
  //
  // Read the three figures, not the verdict: `carried` is the assertion, and
  // the numbers beside it are what make a failure diagnosable rather than
  // just detectable. `prevH` is the height the card had while the PREVIOUS
  // menu was up, so a failure here is self-describing - it names the box the
  // spawn inherited.
  //
  // A cold card has no previous height to compare against, and says so
  // (prevH -1, no verdict) instead of reporting a vacuous pass.
  property real _spawnPrevH: -1
  property real _spawnLayoutH: -1
  property real _spawnSettledH: -1
  property bool _spawnArmed: false

  // Armed on the summon edge and disarmed by the transition's own end, so
  // the probe measures the spawn and cannot keep sampling a card that has
  // since been navigated, resized or closed.
  //
  // A summon into a bundle whose entry page is the SAME page the card already
  // shows produces no height change at all, so there is no spawn to judge and
  // the record stays disarmed. That is not a gap: the artifact needs a size
  // change to be visible, and the case that cannot change size cannot carry
  // one.
  function _armSpawnProbe() {
    // Armed from beginPageTransition, which runs on the open edge before the
    // summoned row set is composed - so the card's height here is still the
    // one it is leaving, which is the whole point of the baseline.
    //
    // The guard is what makes a summon readable as a spawn. Menu.open and
    // Menu.frame are separate properties, so which one lands first is not
    // something to rely on: if the page change is seen first, this runs as a
    // navigation and the baseline would already be the NEW page's height,
    // which compares equal to the first frame and reports a vacuous pass.
    // Requiring the surface to be open - rather than merely not-yet-closed -
    // is the one condition that means "this is a spawn, not a navigation".
    if (!Menu.open) return
    panel._spawnPrevH = panel.height
    panel._spawnLayoutH = -1
    panel._spawnSettledH = -1
    panel._spawnArmed = true
  }

  // The first laid-out height of the spawn, latched once.
  //
  // A PROPERTY CHANGE, not a rendered frame. There is no render hook in this
  // shell to take (no FrameAnimation, no afterRendering anywhere in the tree),
  // and the gap that matters is not "which frame painted" but "which height
  // was the first one the spawn produced" - a question about the value, which
  // is what a binding change reports. On a correct spawn this latches the
  // summoned size; on the bug it latches the inherited one. Both are the
  // geometry in effect when the frame painted, because a QML binding
  // re-evaluates and paints in the same polish.
  //
  // `renderedListH` rather than `height`: this is a value read, so it
  // re-evaluates on demand and latches what the card is actually showing,
  // rather than whatever the `height` binding last produced - which for a
  // reused warm card is the PREVIOUS menu's value, and would make the probe
  // report the bug it exists to catch as the healthy state.
  onRenderedListHChanged: {
    if (panel._spawnArmed && panel._spawnLayoutH < 0)
      panel._spawnLayoutH = panel.regionChromeH + panel.renderedListH
  }

  // The verdict, as a number and a boolean. `drift` is the gap the user saw:
  // how far the first frame sat from where the card came to rest; the rule
  // itself is MenuSpawnProbe's.
  function probeSpawn() {
    const v = MenuSpawnProbe.verdict(panel._spawnPrevH, panel._spawnLayoutH,
      panel._spawnSettledH)
    // False once the spawn has settled, which is the normal state between
    // summons: the record is a completed verdict, not a live one.
    v.armed = panel._spawnArmed
    return v
  }

  color: Ui.solid("background_0")
  border.width: Ui.cardBorder
  border.color: Ui.solid("background_3")
  // A summon composes through several publishes before the summoned
  // page's size exists; the chrome stays hidden until the spawn settles
  // at its final size, then fades in there — no publish-driven resize
  // is ever painted. Navigations never pend, so they are unaffected.
  opacity: panel._summonSpawnPending ? 0 : 1
  Behavior on opacity {
    enabled: MotionPolicy.enabled
    Glide { ms: Ui.fastMs }
  }
  // Contents ride along with the growing/shrinking card: anything past
  // the animated bounds stays clipped instead of painting over the desk.
  clip: true

  anchors.centerIn: parent

  onRowsModelChanged: {
    // Model swap drops the tracked open-slot row -> next rev re-scans once.
    panel._openSlotUid = ""
    panel._openSlotIdx = -1
    panel.queueFit()
    // No seat here. A wholesale install seats itself when its deferred
    // release lands (see _installRows), and an incremental apply has
    // nothing to seat: the keyed sync keeps the current item and shifts
    // its index, which is already the right answer. Re-running the
    // restore on top of that forced the view back to the pre-change
    // scroll offset and zeroed the highlight durations, so every
    // conditional reveal snapped the selection bar and yanked the
    // viewport mid-glide.
    Qt.callLater(panel.reassertFocus)
  }

  Component.onCompleted: Qt.callLater(panel.applyFrameState)

  // --- frame persistence ---

  // One choke point for every push: saves the parent frame first, so
  // back navigation restores the exact viewport at entrance regardless
  // of the entry path (click, Enter, search consume).
  function pushPage(pageId) {
    panel.checkpoint()
    Menu.push(pageId)
  }

  function track() {
    if (!Menu.open || panel.searching || panel.scopedSearching) return
    // Grid pages forget their cursor by design - every summon starts at
    // the top (see applyFrameState), so there is nothing to persist.
    if (panel.gridMode) return
    // A pending navigation selection outranks any currentIndex churn -
    // the ListView's stale index (e.g. 2 after a cached reopen) must
    // not be persisted before applyFrameState seats the intended row.
    if (Menu.pendingSel >= 0) return
    if (Menu.frame && Menu._restorePending[Menu.frame.id] === true) return
    if (list.sweeping === true) return
    // Cursor memory is user motion only: a native index adjustment after
    // a model swap (or a programmatic landing) must never become the
    // remembered seat that a later summon restores.
    if (list.lastSeatCause !== "step" && list.lastSeatCause !== "click") return
    const idx = list.currentIndex
    if (idx < 0 || idx >= panel.rowsModel.length) return
    // A dying delegate from the previous model generation is still truthy
    // here; its uid must match the live rowsModel slot or persisting that
    // transient would clobber the remembered cursor. The restore-pending
    // check above already ran, and nothing between it and here changes the
    // frame, so re-testing it was a second answer to one question.
    const row = panel.gridMode ? grid.currentItem : list.currentItem
    const mItem = panel.rowsModel[idx]
    if (!row || !mItem || !row.itm || row.itm.uid !== mItem.uid) return
    Menu.saveFrame(idx, panel.gridMode ? grid.contentY : list.contentY, mItem.uid)
  }

  // Unconditional flush for push navigation: unlike track it ignores
  // sweeping / _restorePending, so entering a submenu mid-tween or
  // mid-restore still saves the live cursor and scroll.
  function checkpoint() {
    if (!Menu.open || !Menu.frame) return
    // A pending navigation selection means the model on screen is about to be
    // replaced by a DIFFERENT page's rows, so the index describes that page and
    // not this frame. applyFrameState consumes the intent and drops this
    // frame's record with it, so saving here would only leave a record
    // describing a projection that is already gone.
    if (Menu.pendingSel >= 0) return
    if (panel.gridMode) return
    const idx = list.currentIndex
    if (idx < 0 || idx >= panel.rowsModel.length) return
    const itm = panel.rowsModel[idx]
    if (!itm) return
    // Filtered: the model is a trim of this page, not the page. Its index
    // would seat Back on whatever row sits at that number once the trim is
    // dropped, and its contentY is a short list's offset, which means nothing
    // to the full-height page underneath. Re-anchor on the uid - the trim
    // holds the very same item objects - and keep no offset, so the return
    // centres the row instead of a viewport this page never had.
    if (panel.searching || panel.scopedSearching) {
      const at = Menu.visibleIndexOfUid(Menu.frame.id, itm.uid)
      if (at < 0) return
      Menu.saveFrame(at, undefined, itm.uid)
      return
    }
    Menu.saveFrame(idx, list.contentY, itm.uid)
  }

  // Where a row sits in the LIVE model, by uid. Scanning the model rather than
  // the page's items is deliberate: the model is what the cursor has to land
  // on, and an install still in flight is exactly what can leave it out of
  // step with the frame - in which case this reports -1 and the caller keeps
  // the saved index. -1 when the row is not in the model at all.
  function indexOfUid(uid) {
    if (uid === undefined || uid === null || uid === "") return -1
    const rows = panel.rowsModel
    for (let i = 0; i < rows.length; i++) {
      const it = rows[i]
      if (it && it.uid === uid) return i
    }
    return -1
  }

  // View-agnostic cursor seat: both views share rowsModel ordering, so
  // one index drives either. `snap` threads to List.settle so restores
  // land instantly while keyboard steps still ease. `viewH` is the height
  // of the viewport the row is being placed in, for a viewport that is
  // still growing to it (see List.centerTarget).
  function viewSettle(idx, snap, viewH) {
    if (panel.gridMode) {
      grid.settle(idx, snap)
      return
    }
    list.settle(idx, snap, viewH)
  }

  // The seat every filtered install ends on, shared by the bundle search
  // and the "/" quick-filter. The best match is the head of the new
  // projection, and the list has to show it: an install that keeps the
  // current item would otherwise carry the cursor onto whatever survived
  // the re-rank. Re-ranks snap, so the selection bar does not glide after
  // the head while results update.
  function seatFilteredHead() {
    // Both views scan forward from 0 to the first cell they can focus, so
    // a head a guard disabled lands on the best row that can take it.
    if (panel.gridMode) {
      grid.settle(0, true)
      return
    }
    // A pinned bar belongs to an install that is about to put the cursor
    // back on the row it was on. A projection is the opposite - the cursor
    // goes to the head - and the pin would keep the bar on the geometry
    // captured before the query while the cursor moved off that row.
    list.unpinHighlight()
    list.releaseHighlightHold()
    // The head is usually not index 0: every result set opens with a section
    // separator, and List.seat only returns the view to the top for index 0.
    // Any other row is left to the follow, which measures the outgoing
    // delegates during a re-rank and either holds or seats to a stale offset.
    // restoreAt names both halves of the answer in one motionless seat: the
    // first selectable row, and the top of the content.
    list.restoreAt(0, 0)
  }

  // What the view is seated on, and what it is owed when the row set moves
  // underneath it. Qt's ListView holds the same ROW across the moves an
  // install publishes and only shifts its index, so an index taken before
  // the move names a different row after it - and a summon that took its
  // index against a half-built page is owed a row that page never had. An
  // index past the end of a shorter row set is the clamp that started this.
  property int _frameSel: -1
  property string _frameSelId: ""
  // The row that seat is for, named by identity. The index above describes
  // the row set that existed when it was taken; a row appearing or
  // disappearing above it turns that number into a different row, and only
  // the uid survives the move.
  property string _frameSelUid: ""
  // The identity epoch the seat was taken against. A cursor move is the
  // user's only when the row set has not shifted underneath it since, which
  // is what separates "arrowed down a row" from "an install carried the
  // cursor down with the row it was on".
  property int _seatEpoch: -1
  // The focused row's place in the view, owed until the page has settled.
  // -1 = nothing owed.
  //
  // A restore places the row in the turn it runs, and that turn is early:
  // the rows above the row have not measured yet and the card is still
  // resizing, so the place the row is put in is a provisional one - the
  // row lands near where it belongs and stays there. The place is owed
  // until the page settles, and then it is placed for real.
  property int _placeIdx: -1
  // Armed on the summon edge and held until the launch stops being one: a
  // menu launched from closed wants its first entry, every time. A fresh
  // summon already asks for that (openFile/openJson clear viewState and stack
  // the entry frame at sel 0), but the request was implicit - it rode in on
  // an empty viewState - so nothing downstream could tell it from a revisit.
  //
  // Held rather than spent, because a launch composes its entry page before
  // its dead links and guard verdicts resolve: the first install can be a
  // page with its head link missing, and the install that puts it back
  // inserts a row ABOVE the seat, which the view absorbs by carrying the
  // cursor down with the row it was already on. So this names the head of the
  // row set as it stands and re-resolves it after every install the launch
  // triggers. Submenu pushes, back navigation and search landings never set
  // it: they own a remembered row and must keep it.
  property bool _summonSeat: false

  // Forget the seat and every name it was held by. Both edges call this - the
  // summon before arming, the close instead of arming - because the owner id
  // has to go with it: a stale one would make the entry page's first
  // applyFrameState read as another page's seat and retire the launch.
  function resetSeat() {
    panel._frameSel = -1
    panel._frameSelId = ""
    panel._frameSelUid = ""
    panel._seatEpoch = -1
  }

  // A launch ends when the cursor is somewhere the launch did not put it.
  // Read from the index-change handler, where the row the view settled on is
  // known: a key step, a click or a search landing names a row that is not
  // the seat, and from then on the row set owns the cursor again.
  //
  // An install moves the cursor with the row it is on and advances the epoch
  // to do it, so while the row set is still shifting under the seat an index
  // change says nothing about who asked for it - that is the launch's own
  // convergence, and the re-assert is what answers it.
  function releaseSummonSeat() {
    if (!panel._summonSeat) return
    if (panel._epoch !== panel._seatEpoch) return
    const idx = panel.gridMode ? grid.currentIndex : list.currentIndex
    // A cleared cursor is nowhere, not somewhere the launch did not put
    // it: programmatic clears (summon edge, pre-write) must not retire the
    // launch, or the re-seat they exist for never runs and the cursor is
    // left cleared - or later seated from stale memory.
    if (idx < 0) return
    const rows = panel.rowsModel
    const it = idx >= 0 && idx < rows.length ? rows[idx] : null
    if (!it || String(it.uid) !== panel._frameSelUid) panel._summonSeat = false
  }

  // What the view is seated on now, by identity. Recorded after every seat so
  // the next row-set change re-anchors on the row rather than on the number
  // it happened to hold.
  function recordSeat() {
    const idx = panel.gridMode ? grid.currentIndex : list.currentIndex
    const rows = panel.rowsModel
    const it = idx >= 0 && idx < rows.length ? rows[idx] : null
    panel._frameSel = idx
    panel._frameSelId = Menu.frame ? Menu.frame.id : ""
    panel._frameSelUid = it ? String(it.uid) : ""
    panel._seatEpoch = panel._epoch
  }

  // Re-assert the remembered seat, for the frame that asked for it and only
  // once the row set can carry it: across frames this would move a cursor
  // nobody asked to move, and an index past the end is the clamp that
  // started this.
  //
  // A launch is the exception and names no index at all: its seat is the head
  // of the row set as it stands, because the row set it was first given is
  // not the row set the launch ends up showing.
  function _reseatFrameSel() {
    if (!Menu.open || !Menu.frame) return
    if (Menu.frame.id !== panel._frameSelId) return
    if (panel.searching || panel.scopedSearching) return
    if (panel.gridMode) return
    if (panel._summonSeat) {
      // An empty row set is not a page with no head, it is a page that has
      // not arrived: recording a seat against it would leave the launch
      // looking landed.
      if (list.count <= 0) return
      viewSettle(0, true)
      panel.recordSeat()
      return
    }
    if (panel._frameSel < 0) return
    // The row the seat was taken FOR, not the number it was taken at: a guard
    // verdict landing, a section revealing or a dead link coming back can all
    // move rows in between, and a stale index then names whatever now sits
    // there. The index is only the fallback for a row the model no longer
    // carries.
    let want = panel._frameSel
    const at = panel.indexOfUid(panel._frameSelUid)
    if (at >= 0) want = at
    if (want >= list.count) return
    want = panel.seatableNear(want)
    if (want < 0) return
    if (list.currentIndex === want) return
    viewSettle(want, true)
    panel.recordSeat()
  }

  // Put the focused row back where it belongs, now that the page has
  // settled: the rows above it have measured and the card owns its final
  // size, so the place the follow policy puts the row in can be named for
  // real.
  //
  // The user has moved on by the time this runs - a key step takes the
  // cursor elsewhere - and then the row they are on now is the one that
  // matters: the follow policy places it, and this placement is dropped.
  function _placeFocusedRow() {
    const idx = panel._placeIdx
    if (idx < 0) return
    panel._placeIdx = -1
    if (panel.listView.currentIndex !== idx) return
    // The placement, not a seat: the cursor is already on the row, and a
    // landing would take the stillness lease and hold the selection bar
    // still for a gesture the user has not made. The viewport has settled
    // by now, so the placement is against the height it really has.
    panel.listView.placeRow(idx)
    panel.listView.forceLayout()
  }

  function applyFrameState() {
    // Consume a navigation-intended selection exactly once; it outranks
    // anything scroll tracking persisted during the model swap.
    const pending = Menu.pendingSel
    Menu.pendingSel = -1
    if (panel.searching || panel.scopedSearching) {
      if (list.count > 0 || grid.count > 0) viewSettle(pending >= 0 ? pending : 0)
      return
    }
    const f = Menu.frame
    if (!f) return
    let sel
    let y
    // -1 = keep whatever viewSettle positioned (jump-to-row navigation):
    // forcing y=0 after positionViewAtIndex would yank a below-the-fold
    // target back to the top and hide the cursor.
    if (pending >= 0) {
      sel = pending
      const vs = Object.assign({}, Menu.viewState)
      delete vs[f.id]
      Menu.viewState = vs
    } else if (panel.gridMode) {
      // Grid pages always summon at the top - no remembered cursor.
      sel = 0
      y = 0
    } else {
      const saved = Menu.savedFor(f.id)
      sel = saved ? saved.sel : f.sel
      y = saved ? saved.y : 0
      // Re-anchor on the row the seat was taken FOR, not on the number it was
      // taken at. A guard batch landing, a section revealing or a trim dropped
      // can all move rows in between, and a stale index then names whatever
      // now sits there. The uid survives all of those; the index is only a
      // fallback for a row the model no longer carries.
      if (saved && saved.uid !== undefined) {
        const at = panel.indexOfUid(saved.uid)
        if (at >= 0) {
          // The saved offset described the viewport with THIS row in it. Once
          // the row has moved, that offset points elsewhere, so drop it and
          // let the seat centre the row instead.
          if (at !== sel) y = undefined
          sel = at
        }
      }
    }
    // A launch from closed wants its first entry, whatever the view happens
    // to be holding. Stated here rather than left to the empty viewState, so
    // the seat below and every re-assert after it name the same row.
    //
    // What ends the launch is a request naming something else: a pending
    // selection is a push or a search landing, and a frame this seat does not
    // already own is a back navigation returning to a page that kept a
    // remembered row of its own. Everything else is the launch still
    // settling - its own installs keep the intent armed, and their re-assert
    // resolves the head against whatever they installed.
    if (panel._summonSeat
      && (pending >= 0 || (panel._frameSelId !== "" && f.id !== panel._frameSelId)))
      panel._summonSeat = false
    if (panel._summonSeat && pending < 0) {
      sel = 0
      y = 0
    }
    // The seat may name a row a condition has since made unavailable: land on
    // the nearest row that can hold the cursor instead of parking it there.
    const takeable = panel.seatableNear(sel)
    if (takeable >= 0) sel = takeable
    // All pages settle synchronously so the first paint is already at
    // the restored cursor - no row-0 frame, no top-to-center tween.
    // Snap only when no explicit pending selection exists (restore);
    // jump-to-row navigation keeps its settle-and-correct behavior.
    // Seating reads viewport geometry, so seating into the restored
    // viewport never emits a corrective scroll for track to persist.
    const snapRestore = pending < 0
    // The viewport the rows are about to sit in: the card is still the size
    // of the page being left, and it grows to this page's own height as the
    // transition runs. A placement against the height the viewport has NOW
    // names the centre of a viewport that no longer exists - and the engine
    // corrects the view to the real one, visibly, as the card grows. The
    // placement is asked for against the height the viewport is growing to.
    const viewH = panel.gridMode ? 0 : panel._modelListH()
    // Restore path only (pending leaves y undefined): exact seat via
    // the lib - index plus entrance scroll, no glide, no trailing
    // re-center. settle would recenter deferred and wipe the scroll.
    const seatScroll = snapRestore && !panel.gridMode && y !== undefined
    // Pass the final viewport height: on a synchronous page install the live
    // contentHeight/height still describe the outgoing page, and clamping
    // against them would paint the parent at the top for a couple of frames.
    if (seatScroll) list.restoreAt(sel, y, viewH)
    else viewSettle(sel, snapRestore, viewH)
    panel.recordSeat()
    // The place the focused row goes, owed until the page has settled: the
    // seat above runs while the rows above the row are still measuring and
    // the card is still resizing, so the place it puts the row in is a
    // provisional one. The row is the one the cursor is on, not the one the
    // seat asked for: a seat that scanned forward onto the next selectable
    // row landed on a different row than it was given.
    panel._placeIdx = panel.gridMode ? -1 : list.currentIndex
    // Back-navigation seat zeroes highlight durations for two ticks via
    // restoreAt: re-arm at once when settled so a wrap one frame later
    // still glides instead of snapping.
    if (!Menu.slotClosing && panel.expansionNeedH <= 0) list.endSweep()
    Qt.callLater(() => {
      if (!Menu.frame || Menu.frame.id !== f.id || panel.searching) {
        Menu.endRestore(f.id)
        return
      }
      Menu.endRestore(f.id)
    })
  }

  // --- keyboard routing ---

  // Deferred query publishing lives in MenuPanelKeyRoute; the panel keeps
  // thin forwarders under the same names for probes and Menu debug verbs.
  function _flushFieldPublish() { return keyRoute._flushFieldPublish() }
  function flushFieldPublish() { return keyRoute.flushFieldPublish() }
  function onFieldEdited(text) { return keyRoute.onFieldEdited(text) }

  function focusFilter(mode) {
    focusCtrl.openMode = mode === "list" ? "list" : "filter"
    focusCtrl.reassert()
    if (focusCtrl.openMode === "filter") focusCtrl.grabFilter()
  }

  function currentRow() {
    return panel.gridMode ? grid.currentItem : list.currentItem
  }

  // The deepest open child under the page cursor. Delete/Ctrl+D and other
  // row verbs must act on the row the user is actually looking at, not on
  // its outer group (a nested folder would otherwise turn its parent into a
  // deletion confirmation).
  function focusedRow() {
    let row = panel.currentRow()
    for (let depth = 0; depth < 4 && row && row.isGroup
      && typeof row._focusedChildRow === "function"; depth++) {
      if (row.childIndex < 0) break
      const kid = row._focusedChildRow()
      if (!kid || !kid.itm || typeof kid.itm.delCommand !== "string"
        || kid.itm.delCommand === "") break
      row = kid
    }
    return row
  }

  // Grid motion lives in GridList (common/ui/GridList.qml); these stay
  // thin wrappers so cursor correctness keeps one implementation.

  // Remove the current cell from its backing set via its declared forget
  // command. "@forget" routes to the owning page's api (native JSON
  // state); anything else runs as a shell command template. No-op on
  // cells without one; the owner refreshes the grid asynchronously.
  function forgetCurrent() {
    const idx = grid.currentIndex
    if (idx < 0 || idx >= panel.rowsModel.length) return false
    const itm = panel.rowsModel[idx]
    if (!itm || typeof itm.delCommand !== "string" || itm.delCommand === "")
      return false
    const value = itm.value !== undefined ? String(itm.value) : ""
    if (itm.delCommand === "@forget") {
      const api = Menu.dynamicApi(panel.currentPageId)
      if (!api || typeof api.forget !== "function") return false
      api.forget(value)
      return true
    }
    Menu.runCommand(itm.delCommand, value)
    return true
  }

  // --- nested row reveal seat ---
  // A group child's slot is content inside its parent's row. Opening one asks
  // the list to reveal that row; closing one returns the scroll offset under
  // the user's view, on the slot's own clock. This lives on the panel because
  // the panel owns the list - a delegate must not drive List internals itself.
  property real _nestedSeatY: -1
  property bool _nestedSeatPending: false
  // Scroll offset at the FIRST reveal claim on this page. The nested seat
  // holds the child activation offset, which includes the parent's reveal
  // shift; the page-level origin is the offset with no reveal at all.
  property real _revealOriginY: -1
  function _trackRevealOrigin() {
    if (list.autoRevealIndex >= 0 && panel._revealOriginY < 0) {
      panel._revealOriginY = list.contentY
      Menu.trace("panel.origin", { y: Math.round(list.contentY * 10) / 10 })
    }
  }
  // Restore the reveal shift while the slot folds, not after it. The row
  // height publishes one value per frame, so driving contentY from the same
  // value keeps the scroll, the list extent and the card on one clock. A
  // separate tween would land the height first and scroll afterwards.
  property bool _closePageMode: false
  property real _closeStartY: -1
  property real _closeStartH: -1
  property real _closeRestH: -1
  // The row whose slot is folding. Cursor moves during the fold must not
  // retarget the restore at whichever row the selection lands on next.
  property var _closeRow: null
  function _beginPageClose(row) {
    panel._closeRow = row
    panel._closePageMode = true
    panel._closeStartY = list.contentY
    if (panel._resultReveal && panel._resultReveal.row === row) {
      // The landed offset belongs to the restored page. There is no
      // pre-open offset on that page to return to during this fold.
      panel._revealOriginY = panel._closeStartY
      list.autoRevealIndex = -1
    }
    panel._closeStartH = row.height
    panel._closeRestH = row.restHeight
    panel._trackingCloseSeat = true
    // The page close abandons any nested seat: the offset owed is the page
    // origin, not the nested one. There is no deferred pin any more - the
    // nested restore is a live function of its own row - but clear the seat so
    // a later reveal cannot capture a stale offset from this fold.
    panel._nestedSeatY = -1
    panel._nestedCloseStartY = -1
    panel._nestedSeatPending = false
    Menu.trace("panel.pageClose", {
      from: Math.round(panel._closeStartY * 10) / 10,
      to: Math.round(panel._revealOriginY * 10) / 10,
      h: Math.round(panel._closeStartH * 10) / 10,
      rest: Math.round(panel._closeRestH * 10) / 10
    })
    panel._trackCloseSeat()
  }
  // A page or bundle swap destroys the delegate that held the nested slot,
  // so its close never lands. Drop the remembered seat at those edges; a
  // stale offset would be restored into an unrelated page on the next open.
  function _resetNestedSeat() {
    panel._clearResultReveal()
    _nestedSeatY = -1
    _revealOriginY = -1
    _closePageMode = false
    _trackingCloseSeat = false
  }

  function beginNestedReveal() {
    // Each nested slot owns its own reveal origin. A chain of groups reaches
    // deeper offsets at every level; keeping the first seat would return a
    // deep slot's close past the position its own open started from.
    //
    // A close restore can still be in flight when this reveal arrives (a
    // re-open on the tail of the key that just committed the row). Its target
    // is the real pre-open seat; the live contentY is mid-tween, and taking
    // that as the seat leaves the top-level rows shifted by one slot after
    // the next commit.
    const hadPendingSeat = panel._nestedSeatPending && panel._nestedSeatY >= 0
    const seat = hadPendingSeat ? panel._nestedSeatY : list.contentY
    _nestedSeatY = seat
    _nestedSeatPending = false
    _trackingCloseSeat = false
    _closePageMode = false
    _closeRow = null
    Menu.trace("panel.reveal", {
      seat: Math.round(_nestedSeatY * 10) / 10, pending: hadPendingSeat,
      cY: Math.round(list.contentY * 10) / 10, cur: list.currentIndex,
      auto: list.autoRevealIndex
    })
    // A close leaves the claim cleared. Re-arm it so the list's own pursuit
    // can seat the child into view before its slot unfolds.
    if (list.autoRevealIndex < 0 && list.currentIndex >= 0)
      list.autoRevealIndex = list.currentIndex
  }

  function beginNestedRestore(paceMs) {
    Menu.trace("panel.restore", {
      seat: Math.round(_nestedSeatY * 10) / 10,
      cY: Math.round(list.contentY * 10) / 10,
      pace: paceMs, auto: list.autoRevealIndex, anim: list.debugAnimRunning
    })
    // Each close owns its own seat. The pin of a previous close clears the
    // shared seat, so a later close in the same chain would otherwise get no
    // tracking at all and its row would collapse with the scroll frozen.
    const hadSeat = _nestedSeatY >= 0
    _nestedSeatPending = hadSeat
    // One paced seat back to the nested origin, on the closing slot's own
    // duration and curve: it starts and lands with the fold, so the scroll
    // and the close are one motion. No deferred writer is needed - the pin
    // that used to follow this seat was the source of the late stale write,
    // and removing it leaves nothing that can fire after a parent close.
    const row = list.currentItem
    _nestedCloseStartY = list.contentY
    // Suspend the page-level pursuit while the child folds; its target is the
    // parent's settled bottom, which is still below the view here.
    Menu.trace("panel.clear", { site: "nestedRestore", auto: list.autoRevealIndex })
    list.autoRevealIndex = -1
    _trackingCloseSeat = true
    // A nested slot opened in the same chain as its parent's page reveal can
    // capture the PRE-reveal offset: both seats are still 0 while the reveal
    // is about to take the page row to 159. That scroll belongs to the parent,
    // which restores it on its own close. Nothing in this nested fold owes a
    // page-level seat, so scrolling to the captured offset here would yank
    // the still-open parent out of view and make the fit wake up and correct
    // it one frame later.
    const sameAsPageOrigin = panel._revealOriginY >= 0
      && Math.abs(panel._nestedSeatY - panel._revealOriginY) < 0.5
    if (hadSeat && !sameAsPageOrigin
      && Math.abs(list.contentY - _nestedSeatY) > 0.5)
      list.seatTo(_nestedSeatY, true, "nested-restore", paceMs)
  }
  property real _nestedCloseStartY: -1

  property bool _trackingCloseSeat: false
  function _closeSeatDone() {
    if (!panel._trackingCloseSeat) return
    panel._trackingCloseSeat = false
    if (panel._closePageMode) {
      const y = panel._revealOriginY
      // The last height change lands the row at rest; put the offset exactly
      // on its origin so a fractional frame cannot leave it a pixel short.
      if (y >= 0 && list && Math.abs(list.contentY - y) > 0.05)
        list.seatTo(y, false, "close-land")
      Menu.trace("panel.closeLand", {
        from: Math.round(panel._closeStartY * 10) / 10,
        to: Math.round(y * 10) / 10,
        cY: Math.round(list.contentY * 10) / 10
      })
      // Nested closes share this page-level origin; only the page row's own
      // close consumes it. Clearing it at a nested edge would make the last
      // fold restore to a mid-chain offset instead of the pre-open offset.
      if (panel._resultReveal && panel._resultReveal.row === panel._closeRow)
        panel._clearResultReveal()
      panel._revealOriginY = -1
      panel._closePageMode = false
      panel._closeRow = null
      panel._closeStartY = -1
      panel._closeStartH = -1
      panel._closeRestH = -1
      panel._nestedSeatY = -1
      panel._nestedCloseStartY = -1
      panel._nestedSeatPending = false
    }
  }
  function _trackCloseSeat() {
    const row = panel._closePageMode ? panel._closeRow : list.currentItem
    if (!row || !_trackingCloseSeat) return
    let target
    if (panel._closePageMode) {
      const span = Math.max(1, panel._closeStartH - panel._closeRestH)
      const p = Range.clamp01((panel._closeStartH - row.height) / span)
      const origin = panel._revealOriginY >= 0 ? panel._revealOriginY : panel._closeStartY
      target = panel._closeStartY + (origin - panel._closeStartY) * p
      Menu.trace("panel.closeUnison", {
        p: Math.round(p * 100) / 100,
        h: Math.round(row.height * 10) / 10,
        target: Math.round(target * 10) / 10,
        cY: Math.round(list.contentY * 10) / 10
      })
    } else {
      // The paced nested-restore seat owns the scroll for this fold. Starting
      // on the same edge with the slot's own duration and curve already makes
      // the two one motion; a second writer here would only cut the ride short
      // and land the remainder in one frame.
      return
    }
    if (Math.abs(target - list.contentY) >= 0.05)
      list.seatTo(target, false, "close-track")
  }

  function nestedSlotFinished() {
    Menu.trace("panel.finished", {
      seat: Math.round(_nestedSeatY * 10) / 10,
      cY: Math.round(list.contentY * 10) / 10,
      auto: list.autoRevealIndex, anim: list.debugAnimRunning
    })
    // A PARENT close that began while this slot was still folding owns the
    // offset now: its page close rides the fold down and lands on the
    // pre-open origin by itself. The nested seat belongs to the open that
    // close has already scrolled back past; writing it here would push the
    // old offset back over the restore.
    if (panel._closePageMode) {
      panel._nestedSeatPending = false
      return
    }
    // The paced restore seat lands on the origin; nothing is left to write.
    // Drop the seat so a later reveal cannot capture a stale offset.
    panel._nestedSeatY = -1
    panel._nestedCloseStartY = -1
    panel._nestedSeatPending = false
    // The parent slot is settled now. Re-arming its reveal claim against the
    // settled geometry keeps the next step from dragging the view.
    if (list.currentIndex >= 0) panel._rearmOpenSlot()
  }

  function moveGridCell(step) { return keyRoute.moveGridCell(step) }
  function moveGridRow(step) { return keyRoute.moveGridRow(step) }

  // ctrl-i descriptions belong to the ACTIVE entry: moving the cursor
  // closes whatever description was left open behind. The close is
  // deferred out of the ListView's own notification path - mutating
  // service state mid-layout is re-entrancy fuel for escape handling.
  property var _lastCursorItem: null
  // Cursor index and offset at search entry. Erasing a query returns to the
  // page rows; when the frame has no seat for this page, an expanded row keeps
  // its slot and grown card while the selection bar - the slot's only
  // background - sits on another row. Restore the entry position.
  property int _searchReturnIdx: -1
  property real _searchReturnY: -1
  property string _searchReturnPage: ""
  // The saved row by identity. The exit write replaces the projection with
  // the page, and the saved index may not exist in the projection at all -
  // the view restores this row once the page's model has landed (see
  // List.keepRow), so no seat runs against a row set that cannot hold it.
  property string _searchReturnUid: ""
  // True for the install that leaves global search back onto the page. That
  // install must not carry the result row across the model swap by identity:
  // the row under the cursor is a search hit, and the seat the user left is
  // restored separately. Letting _writeRecords keep it paints the hit under
  // the bar for one frame before the saved seat wins - the Reload flash.
  readonly property bool _searchReturnPending: panel._searchReturnIdx >= 0
    && !panel._searchClearByResult
  // A result landing owns the cursor on the page it lands on. Its query clear
  // still runs through the search edge; without a token the search restore
  // waiter cannot tell that the seat it saved belongs to an older intent.
  property bool _searchClearByResult: false
  // Same contract for the "/" filter. Its projection is a trim of the current
  // page, so a hit that is not on the page (a nested child shown at the top
  // register) destroys the delegate the cursor was on. Capture the page seat
  // at arm time and give it back on clear, or the page returns with the bar
  // on row 0 and a scroll offset no page row owns.
  property int _scopedReturnIdx: -1
  property real _scopedReturnY: -1
  property string _scopedReturnUid: ""
  property string _scopedReturnPage: ""
  property int _scopedReturnChild: -1
  // The filter was armed on an expanded row, so its clear restores an open
  // slot whose unfold drives the card. The trim's height is that grow's floor.
  property bool _scopedReturnOpen: false
  // Armed while a mode swap owes the page its old cursor and scroll seat.
  // Every claim rearm waits for this to clear: an arm made against the
  // projection's transient short viewport seats the restored row past where
  // the user left it. The restore edge owns the claim until it has settled.
  property bool _restoreSeatPending: false
  // Set by a row that cleared the filter by ACTING on a result. That row is
  // now open (or its command ran), so the arm-time seat belongs to a different
  // intent and must not pull the cursor back off it.
  property bool _scopedClearByAction: false

  // A programmatic landing moves the cursor without the gesture's
  // "leaving a row collapses it" step. Fold every other open slot on the page
  // so an expansion from before the query cannot trail the result row.
  function _collapseOtherOpenRows(keepUid) {
    for (let i = 0; i < panel.rowsModel.length; i++) {
      const it = panel.rowsModel[i]
      if (!it || String(it.uid) === keepUid) continue
      if (!Menu.isExpanded(it) && !Menu.infoOpen(it)) continue
      const row = list.itemAtIndex(i)
      if (row && typeof row.collapse === "function") row.collapse()
      else {
        Menu.setExpanded(it, false)
        Menu.setInfo(it, false)
      }
    }
  }

  function closeTrailingInfo() {
    const idx = list.currentIndex
    const cur = idx >= 0 && idx < panel.rowsModel.length ? panel.rowsModel[idx] : null
    const prev = panel._lastCursorItem
    panel._lastCursorItem = cur
    if (prev && prev !== cur && prev.uid !== undefined && Menu.infoOpen(prev)) {
      Menu.setInfo(prev, false)
    }
  }

  // Deferred search-result consumption (see activateCurrent).
  property var pendingResult: null

  // Search-result landings operate on the target row only after the teleport
  // and every panel motion have come to rest. The wait used to be a two-turn
  // Idle poll with a structural attempt cap and a wall-clock motion deadline:
  // it could catch a momentarily quiet gap, or run late against a panel still
  // moving. Quiet is now one derivation of the live signals, and the target
  // row is read inside that binding, so QML re-evaluates it on every motion
  // edge and on the row's arrival (including guard properties that settle a
  // frame after install). A waiter runs exactly once, on the first frame
  // where both hold - no attempts, no deadline, no snapshots.
  MenuSettledWaiters {
    id: settledWaiters
    ready: panel._settledReady
    rowSource: () => panel.currentRow()
  }
  property alias _settledWaiters: settledWaiters.waiters

  function _settledRowOk() {
    return settledWaiters.rowOk()
  }

  readonly property bool _settledReady: Menu.open
    && !panel._swapping && !Menu.slotClosing
    && !panel._fitPending && !panel._transitionActive
    && !panel._heightAnimating && !slideAnim.running
    && list.sweeping !== true && list.moving !== true
    && Menu.pendingSel < 0
    && panel._settledRowOk()

  function _drainSettled() {
    settledWaiters.drain()
  }

  function whenSettled(fn, guard) {
    settledWaiters.whenSettled(fn, guard)
  }

  Connections {
    target: Menu

    // A request aimed at a panel that is gone has no target. Clearing here
    // also releases waiters whose row never arrived because that page went
    // away, so they cannot fire on an unrelated row of a later open.
    function onOpenChanged() {
      if (!Menu.open) {
        settledWaiters.cancel()
        // A close mid-fade otherwise leaves the text input invisible.
        panel.finishResultFade()
        // A mode edge abandoned by a close owes no seat. Leaving the gate
        // armed would silence every claim rearm on the next summon, and a
        // staged action could publish onto a closed panel.
        panel._restoreSeatPending = false
        panel._searchReturnPage = ""
        list.dropKeepRow()
        // A publish owed by a keystroke that landed inside the closing fade
        // has no panel to install into. Drop it so the next open starts with
        // no latch and its first edit publishes normally.
        keyRoute._fieldPublishPending = false
        keyRoute._fieldPublishText = ""
        panel.resetViewFade()
      }
    }
  }

  // Two-phase result handoff, mode fade and group-result reveal live in
  // MenuPanelResultFade: it owns the one handoff progress value, the view-fade
  // value and their four animations. The panel aliases every property and
  // forwards the function names, so the filter bar, view tree, height flow,
  // frame trace, row install and keyboard routing keep one state store.
  property alias handoff: resultFade.handoff
  readonly property alias handoffActive: resultFade.handoffActive
  property alias _handoffReveal: resultFade._handoffReveal
  readonly property alias handoffOutK: resultFade.handoffOutK
  readonly property alias handoffInK: resultFade.handoffInK
  readonly property alias handoffPageOpacity: resultFade.handoffPageOpacity
  readonly property alias handoffTextOpacity: resultFade.handoffTextOpacity
  property alias _pageSlideOpacity: resultFade._pageSlideOpacity
  property alias _resultPending: resultFade._resultPending
  property alias viewFade: resultFade.viewFade
  property alias _viewFadeAction: resultFade._viewFadeAction
  property alias _resultReveal: resultFade._resultReveal
  property alias _resultRevealProgress: resultFade._resultRevealProgress
  readonly property alias _resultRevealReady: resultFade._resultRevealReady
  readonly property NumberAnimation handoffOutAnim: resultFade.handoffOutAnim
  readonly property NumberAnimation handoffInAnim: resultFade.handoffInAnim

  function resetViewFade() { return resultFade.resetViewFade() }
  function beginResultFade(it) { return resultFade.beginResultFade(it) }
  function commitResultFade() { return resultFade.commitResultFade() }
  function finishResultFade() { return resultFade.finishResultFade() }
  function _startModeFadeIn() { return resultFade._startModeFadeIn() }
  function fadeModeChange(action) { return resultFade.fadeModeChange(action) }
  function consumePendingResult() { return resultFade.consumePendingResult() }
  function _clearResultReveal() { return resultFade._clearResultReveal() }
  function _attachResultReveal(reveal, row) {
    return resultFade._attachResultReveal(reveal, row)
  }

  // Result landing and keyboard commit/escape chains live in
  // MenuPanelActivation; all shared state remains owned by this panel and is
  // routed through `panel`, so the key route, filter bar, row install, Menu
  // singleton and probes keep their contracts.
  function applyResult(it) { return activation.applyResult(it) }
  function seatUidChain(it, targetUid, chain, reveal) {
    return activation.seatUidChain(it, targetUid, chain, reveal)
  }
  function activateCurrent(shift) { return activation.activateCurrent(shift) }
  function activateItem(itm) { return activation.activateItem(itm) }
  function toggleInfoCurrent() { return activation.toggleInfoCurrent() }
  function escapeChain() { return activation.escapeChain() }
  function backspaceEmptyChain() { return activation.backspaceEmptyChain() }
  function jumpEnd(last) { return activation.jumpEnd(last) }
  function isSelectableIndex(index) { return activation.isSelectableIndex(index) }
  function seatableNear(index) { return activation.seatableNear(index) }
  function seatPastUnavailable() { return activation.seatPastUnavailable() }
  function focusIndex(index) { return activation.focusIndex(index) }
  function applyModelSelection(item, page, ancestors) {
    return activation.applyModelSelection(item, page, ancestors)
  }


  // --- keyboard routing ---

  // Key vocabulary, press/release dispatch, hold cadence and deferred field
  // publishing live in MenuPanelKeyRoute; the panel owns all resulting state.
  // The root Keys handlers forward here so event bubbling stays unchanged.
  readonly property var _keyCodes: keyRoute._keyCodes
  readonly property var _keyNames: keyRoute._keyNames
  function keyRouteCtx(event) { return keyRoute.keyRouteCtx(event) }
  function handleKey(event) { return keyRoute.handleKey(event) }
  function stepCurrent(direction) { return keyRoute.stepCurrent(direction) }
  function beginStepHold(direction) { return keyRoute.beginStepHold(direction) }
  function endStepHold() { return keyRoute.endStepHold() }
  function moveSelection(direction, autoRepeat) { return keyRoute.moveSelection(direction, autoRepeat) }

  Keys.onPressed: event => panel.handleKey(event)

  Keys.onReleased: event => {
    const name = panel._keyNames[event.key] || ""
    if (name === "plus" || name === "equal" || name === "minus" || name === "underscore") {
      // Some platforms send a release/press pair for each auto-repeat tick.
      if (event.isAutoRepeat !== true) panel.endStepHold()
      event.accepted = true
    }
  }

  onActiveFocusChanged: if (!activeFocus) panel.endStepHold()

  Connections {
    target: Menu

    function onOpenChanged() { if (!Menu.open) panel.endStepHold() }
  }

  // Focus glue - editor rows always win; otherwise delegate to
  // PanelFocus so list/filter ownership matches other panels.
  // Every path that can move focus lands here (field focus, model swaps,
  // open/close, rev). No polling.
  function reassertFocus() {
    if (!Menu.open) return
    const row = list.currentItem
    const child = row && row._focusedChildRow ? row._focusedChildRow() : null
    if (Menu.traceEnabled) {
      Menu.trace("focus.reassert", {
        rowEditor: !!(row && row.editorOpen),
        childEditor: !!(child && child.editorOpen),
        child: child ? String(child.itm?.id ?? "") : "",
        search: searchField.focused, sink: focusCtrl.keySink.activeFocus
      })
    }
    if (child && child.editorOpen) {
      child.grabEditorFocus()
      return
    }
    if (row && row.editorOpen) {
      row.grabEditorFocus()
      return
    }
    // Keep PanelFocus' serviceVisible in sync (it watches Menu.open)
    // and let it decide list vs filter ownership.
    // A result handoff keeps the query alive through the results' fade-out.
    // Reasserting filter focus here would put the border back on the field
    // until the page switch, fading it with the reveal instead of the fold.
    if (!panel.handoffActive
      && (searchField.focused || focusCtrl.mode === "filter" || panel.searching)) {
      focusCtrl.mode = "filter"
      if (!searchField.focused) searchField.grabFocus()
      return
    }
    if (!focusCtrl.keySink.activeFocus) focusCtrl.keySink.forceActiveFocus()
  }

  function debugSetCurrentIdx(idx) {
    const previous = panel.currentRow()
    list.seat(idx, "step")
    if (previous && previous !== panel.currentRow()) {
      if (previous.expanded) previous.collapse()
      panel.closeTrailingInfo()
    }
    return list.currentIndex
  }

  // Ground truth for `menu probe` lives in MenuPanelProbe: it samples live
  // panel state and delegate geometry on demand only.
  function probeSnapshot() { return panelProbe.probeSnapshot() }


  // Deep trace and frame-sync diagnostics live in MenuPanelFrameTrace; the
  // panel owns the trace ring and arm flags, the sampler owns the clocks.
  MenuPanelFrameTrace {
    id: frameTrace

    panel: panel
    list: panel.list
    listBox: panel.listBox
    filterBar: filterBar
  }

  function _deepNum(v) { return frameTrace._deepNum(v) }
  function _deepRow(r, depth) { return frameTrace._deepRow(r, depth) }
  function deepSnapshot() { return frameTrace.deepSnapshot() }
  function deepStart(phase) { return frameTrace.deepStart(phase) }
  function deepMark(phase) { return frameTrace.deepMark(phase) }
  function deepStop() { return frameTrace.deepStop() }
  function deepFramesJson(from, count) { return frameTrace.deepFramesJson(from, count) }

  // --- deep live trace -------------------------------------------------
  // A frame sampler for the running shell. Armed only by `debugDeep`, it
  // records every visible row and every open dropdown at each tick, beside
  // the reactive verdicts that decide the card and the viewport. The test
  // suite reads the ring with `probeDeep` and asserts frame sequences, not
  // just the state a gesture happens to end in.

  property bool deepArmed: false
  property string deepPhase: ""
  property var deepFrames: []
  readonly property int deepLimit: 600

  // Filter block: the header component owns the field's input contract (role,
  // chip, hint, the four routes); the panel keeps what those routes do and
  // reads the field through the alias below, so SearchScope's call sites are
  // unchanged.
  MenuFilterBar {
    id: filterBar

    anchors.top: parent.top
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.margins: Ui.outerPad
    height: Ui.filterH
    scoped: Menu.scopedActive
    // The result handoff and the mode fade are two readings of one field
    // contract: the border and ghost leave with whichever transition is
    // running, and the query text fades with the view it belongs to.
    handoff: Math.max(panel.handoff, 1 - panel.viewFade)
    queryOpacity: panel.handoffTextOpacity * panel.viewFade

    onEdited: text => panel.onFieldEdited(text)
    // TextInput consumes Enter to emit accepted; route it here since it
    // never reaches the panel handler while the field holds focus.
    onAccepted: text => panel.activateCurrent(false)
    onEscaped: panel.escapeChain()
    // Backspace on an empty field leaves Filter mode, like Esc with empty
    // input does - but never pops or closes (Launcher parity: stepBack
    // only exits the mode). Regular search already exits via query-empty;
    // the "/" filter stays armed with an empty query by design, so without
    // this it could never be left by Backspace.
    onBackspaceEmpty: panel.backspaceEmptyChain()
    // Clicking in or out of the field moves focus natively; assert ownership
    // immediately instead of waiting for the healer.
    onFieldFocusChanged: Qt.callLater(panel.reassertFocus)
  }

  // The field itself, for the text/focus/word-editing routes below.
  property alias searchField: filterBar.field

  // The list/grid view tree, slide tween and empty-state chrome live in
  // MenuPanelViewTree; the panel aliases its handles so every existing
  // caller and probe sees the same list, grid, listBox and slideAnim.
  MenuPanelViewTree {
    id: viewTree

    anchors.top: filterBar.bottom
    anchors.left: parent.left
    anchors.right: parent.right
    anchors.bottom: parent.bottom
    panel: panel
    listModel: listModel
  }

  property alias listBox: viewTree.boxHandle
  property alias list: viewTree.listHandle
  property alias grid: viewTree.gridHandle
  property alias pageHost: viewTree.pageHostHandle
  readonly property ParallelAnimation slideAnim: viewTree.slideHandle

  PointerGuard {}

  onHeightChanged: if (Menu.traceEnabled) Menu.trace("frame.cardH", {
    h: Math.round(panel.height * 10) / 10, y: Math.round(panel.y * 10) / 10,
    live: Math.round(panel._slotRegionH * 10) / 10,
    reg: Math.round(panel._slotRegionH * 10) / 10,
    slot: Menu.slotClosing, nest: panel._nestedSeatPending
  })
  onYChanged: if (Menu.traceEnabled) Menu.trace("frame.cardY", {
    y: Math.round(panel.y * 10) / 10, h: Math.round(panel.height * 10) / 10
  })

  // keySink lives inside PanelFocus (focusCtrl.keySink); callers use it
  // directly, with no panel-level alias.
}
