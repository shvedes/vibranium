pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.features.menu
import Vibranium.Common.Ui 1.0

// Rendered view tree for the menu card, split from MenuPanel along the
// presentation boundary. Owns the list/grid pair, the slide tween for
// submenu navigation and the empty-state chrome; MenuPanel aliases the box,
// views and slide animation so probes, row sync, install and keyboard routing
// keep their existing handles.
//
// One height contract: listBox.height is panel.layoutListH, the same number
// the card renders through renderedListH, and a page slide only animates the
// container's x and opacity - delegates are untouched.
Item {
  id: root

  required property var panel
  required property Item filterBar
  required property var listModel

  // Public handles aliased by MenuPanel; ids inside this component are not
  // visible to the parent component.
  readonly property Item boxHandle: listBox
  readonly property List listHandle: list
  readonly property GridList gridHandle: grid
  readonly property Item pageHostHandle: pageHost
  readonly property ParallelAnimation slideHandle: slideAnim

  // List box: its own region below the filter, separated by a structural
  // gap. Height = content when short, clamped to the available ceiling.
  Item {
    id: listBox

    anchors.top: root.filterBar.bottom
    anchors.topMargin: Ui.listTopGap
    anchors.left: parent.left
    anchors.leftMargin: Ui.outerPad
    anchors.right: parent.right
    anchors.rightMargin: Ui.outerPad
    height: root.panel.layoutListH

    // Submenu navigation slide: entering pushes content in from the
    // right, popping brings it back from the left. One container-level
    // motion - delegates stay untouched.
    property int lastDepth: -1

    function slideFor(depth, transitionGen, launchWhileMasked) {
      // Closed surface never slides: a closed menu runs no row rebuild,
      // so any page-id churn it sees must not consume the first-open
      // seat or start the tween off-screen.
      if (!Menu.open) return
      // A search-result handoff derives pageHost opacity from handoff. Keep
      // the depth bookkeeping current but leave that value alone; a
      // same-depth snap here would show the whole swap in one frame.
      if (root.panel.handoffActive) {
        listBox.lastDepth = depth
        return
      }
      if (transitionGen !== undefined && transitionGen !== root.panel._transitionGen) return
      if (root.panel._fitPending || root.panel._transitionActive) {
        if (launchWhileMasked !== true) return
      }
      // First appearance after cold boot (lastDepth -1): seat the page
      // instantly. Animating here reads as a left-to-right slide of the
      // selected background on open.
      if (listBox.lastDepth === -1) {
        listBox.lastDepth = depth
        slideAnim.stop()
        pageHost.x = 0
        root.panel._pageSlideOpacity = 1
        return
      }
      // Same depth, no navigation (summon-time page switch after the
      // open seat above): snap, never slide.
      if (depth === listBox.lastDepth) {
        slideAnim.stop()
        pageHost.x = 0
        root.panel._pageSlideOpacity = 1
        return
      }
      // Every navigation tweens, including the first: seating the first
      // push leaves opacity at 1 while the raw swap (model reset,
      // delegate pop-in, card resize, scroll settle) plays out visibly,
      // which reads as a bounce. The tween starts at opacity 0 and
      // masks the swap underneath. Measured: the first tween runs
      // frame-clean, caches fill synchronously before it starts.
      const dir = depth >= listBox.lastDepth ? 1 : -1
      listBox.lastDepth = depth
      // Kill switch: snap the page into place and stop any in-flight
      // slide instead of running the tween.
      if (!MotionPolicy.enabled) {
        slideAnim.stop()
        pageHost.x = 0
        root.panel._pageSlideOpacity = 1
        return
      }
      pageHost.x = dir * 48
      root.panel._pageSlideOpacity = 0
      slideX.from = dir * 48
      slideX.to = 0
      slideFade.from = 0
      slideFade.to = 1
      slideAnim.restart()
    }

    // The card height tween lives in MenuPanelHeightFlow; this container
    // only owns the page slide.
    ParallelAnimation {
      id: slideAnim

      NumberAnimation {
        id: slideX
        target: pageHost
        property: "x"
        to: 0
        duration: Ui.fastGraceMs
        easing.type: Easing.OutCubic
      }
      NumberAnimation {
        id: slideFade
        target: root.panel
        property: "_pageSlideOpacity"
        to: 1
        duration: Ui.fastGraceMs
        easing.type: Easing.OutCubic
      }
    }

    Item {
      id: pageHost

      x: 0
      y: 0
      width: listBox.width
      height: listBox.height
      // One presentation of the two shared progress values: the result
      // handoff owns the page-swap edges, and viewFade masks a mode switch.
      // Outside both, the ordinary submenu slide value shows through.
      opacity: (root.panel.handoffActive
        ? root.panel.handoffPageOpacity : root.panel._pageSlideOpacity) * root.panel.viewFade

      List {
        id: list

        traceDebug: Menu.traceEnabled
        visible: !root.panel.gridMode
        // The card's own screen ceiling, published for delegates that host a
        // scrollable dropdown. A long group caps its viewport against this so
        // the row it publishes back is one the card can grow to show, instead
        // of a column whose lower children are clipped by the window.
        slotCeilingH: root.panel.screenMaxListH
        // Unbound while the grid shows: the grid renders the same row set,
        // so Entry delegates (Texts, TextMetrics, icons, slots) built here
        // would be shaped, measured and tracked for rows nobody sees -
        // thousands of them on picker bundles. Every grid-mode reader of
        // this view branches to the grid or tolerates an empty one.
        model: root.panel.gridMode ? null : root.listModel
        // Center-lock scrolloff: keyboard steps keep the cursor riding
        // the viewport middle while scrolling is possible. Steps ease
        // while animations run, jump while off.
        smoothScroll: MotionPolicy.enabled
        // Row-set motion is library-driven (see common/ui/List): the
        // transitions and the emerge-from-behind effect live there, so every
        // list reveals the same way. Only the GATE is the panel's - it knows
        // whether this row set is gliding or was rebuilt wholesale.
        rowMotion: root.panel.syncAnimated
        // Small lists stay fully instantiated (same gate as the
        // launcher): a far-end wrap target always has a live delegate,
        // so the follow tweens to measured geometry instead of snapping
        // through positionViewAtIndex on a missing item. A search
        // projection is the exception: it changes on every keystroke and
        // a broad query can hold dozens of hits, so full instantiation
        // would build and tear down every Entry per key. The viewport and
        // a short buffer are enough - a projection seats its own head and
        // never needs a far-end target pre-built.
        autoCache: !root.panel.searching && !root.panel.scopedSearching
        // Sliding selection lives in common/ui/List (library-driven):
        // one bar gliding behind transparent delegates. Only the motion
        // gate stays here - it snaps while searching and while any slot
        // is open or closing.
        highlightMotion: root.panel.highlightMotion

        anchors.fill: parent
        interactive: false
        // NO trailing space here: outerPad below the region is the single
        // bottom-gap authority. An in-content pad would stack with it on
        // short lists (22px) while scrollable lists showed only 10.
        trailSpace: 0

        // The list is the reveal mechanism for open slots in every
        // regime - the card only grows when the slot cannot fit, so
        // pursuit must be able to scroll the open row into view even on
        // hugging pages. Pursuit follows the open row's live geometry
        // while a slot is open (autoRevealIndex >= 0).
        // A landing's short viewport would ask pursuit to scroll past the
        // final seat. Re-enable pursuit when the result geometry can answer.
        autoRevealEnabled: root.panel._resultRevealReady
        // An open slot must be chased, not snapped: the pursuit re-derives
        // its bottom-align seat on every height step and bends the tween
        // already in flight (List.qml pursue), so a dropdown unfolding
        // under the cursor glides and still rests on the seat the snap
        // took. Same flag the launcher sets; MotionPolicy stays the only
        // animation gate (List multiplies it in).
        //
        // No page-transition gate: heightAnim tweens the CARD height
        // (_animatedListH -> renderedListH), while this view's height is
        // the live layoutListH binding, so a transition never ramps the
        // viewport a pursuit target is derived from.
        pursuitAnimated: true
        restingContentHeight: root.panel.gridMode ? 0 : root.panel.modelContentH()

        rowIdentity: index => {
          if (index < 0 || index >= list.count) return String(index)
          // `?? index` is the floor under the identity, and what it is for
          // is the sharing: an empty lookup that reached the table as the
          // string "undefined" would be one key claimed by every such row,
          // and a contested identity is refused for learning. Degrading to
          // the index keeps one row on one entry.
          //
          // Read off the MODEL rather than off panel._records: the model is
          // what the view is reading, and the two are briefly out of step
          // while the model is diffing.
          return String(root.listModel.values[index]?.uid ?? index)
        }
        // Identity epoch for the height table: advances only when an
        // install changed the key sequence, so a payload-only change
        // keeps the measured heights and a key-set change prunes the rows
        // the new key set no longer claims. A ScriptModel has no key-set
        // flag and no revision, so panel.identityRevision is the counter -
        // see its declaration for why it is a counter and not the
        // sequence.
        //
        // It is the only way a key-set change is visible to the table.
        // The model diffs a changed row set instead of replacing it, so
        // the table is not cleared on every install any more; what is left
        // is the count, the two endpoint identities and this term. The
        // table re-learns from the live delegates on the next seat (small
        // lists are fully instantiated, so live geometry answers every
        // seat meanwhile), and the epoch prunes the rows the new key set
        // drops.
        identityRevision: root.panel.identityRevision
        clip: true

        isSelectable: index => root.panel.isSelectableIndex(index)
        // Never learn a row while ITS OWN description/dropdown/editor
        // slot is open: slot-inflated rows poison the average (short
        // far-end seats). Per-row store state, never global geometry:
        // expansionNeedH stays raised through the whole close ease and
        // would block learning settled rows too (including separators,
        // which are never visited and would sit at the average
        // forever). State flips the same tick as the keypress, and the
        // close latch is this row's own, so an unrelated slot closing
        // somewhere else never holds a settled row out of the table.
        measureGuard: index => {
          const it = index >= 0 && index < root.panel.rowsModel.length ? root.panel.rowsModel[index] : null
          return it ? (!Menu.isSlotClosing(it) && !Menu.infoOpen(it) && !Menu.isExpanded(it)) : true
        }

        onCurrentIndexChanged: {
          root.panel.closeTrailingInfo()
          root.panel.releaseSummonSeat()
          root.panel.track()
        }
        // A seat that landed has moved the content, so where the claim sits
        // relative to the viewport has changed. The claim itself is constant
        // for an unfold; contentY is the other term in the shortfall, and it
        // only moves on a real seat - never per frame, so re-latching here
        // cannot restart the region tween.
        onAutoRevealIndexChanged: root.panel._trackRevealOrigin()
        onMotionFinished: {
          root.panel.track()
          root.panel._latchClaim()
        }
        onMovingChanged: if (!moving) root.panel.track()

        // Conditionally revealed rows slide out from behind the row above
        // them (their "parent"); hidden ones slide back and fade. Neighbors
        // ease into place. Suppressed entirely for wholesale swaps (search,
        // page navigation, bundle load) where everything changes at once.
        //
        // `syncAnimated` is the whole policy, published once by
        // _installRows from the row-sync plan; GridList runs the same
        // four transitions off the same flag. Nothing here decides when
        // rows should move, so nothing here can decide it twice.
        delegate: Entry {
          id: rowItem

          itm: modelData
          sel: list.currentIndex === index
          searchResult: root.panel.searching
            || (modelData && modelData.scopedResult === true)
          // The card is mid-width for as long as the width glide runs; the
          // row uses it to reveal its copy with the growth.
          cardSettling: root.panel.widthSettling
          width: list.width

          // Closes the loop the model's per-row close latch opens.
          // setExpanded/setInfo arm it at the collapse choke point, where no
          // DropdownSlot is in scope, and only the row's own slot knows when
          // the close landed - it publishes that by dropping `closing` in the
          // same tick it emits closeFinished. slotMotionMs is that window in
          // one number (non-zero while any of the row's slots is open OR
          // mid-close), so going still IS the close reaching its end, for a
          // short slot and a tall one alike. A reopen inside the grace
          // window never goes still, so the latch just re-arms.
          Connections {
            target: rowItem

            function onSlotMotionMsChanged() {
              const ms = rowItem.slotMotionMs
              Menu.trace("panel.slotMs", {
                id: String(rowItem.itm?.id ?? ""), ms: ms,
                closing: Menu.isSlotClosing(rowItem.itm),
                slots: root.panel.expansionNeedH
              })
              // The row's motion is one of the signals the fit's settle gate
              // reads; re-check the pending fit on both the open and the
              // landing edge, not only when the row goes still.
              root.panel._tryFit()
              if (ms > 0) return
              root.panel._closeSeatDone()
              // The collapse has landed: the width pace may drop its slot
              // latch now (it was held for the fold that just finished).
              root.panel._slotMsLatch = 0
              Menu.slotCloseFinished(rowItem.itm)
            }

            function onHeightChanged() {
              // One clock: the row's own unfold drives the card and viewport.
              // The region follow is a plain write (no tween to re-arm), so
              // per-frame updates are exactly what it needs.
              root.panel._followSlotRow()
              if (root.panel._trackingCloseSeat) root.panel._trackCloseSeat()
            }

            function onSlotCloseStarted() {
              // This edge is the last fold of a reveal chain: the page row's
              // slot closes with no nested child open. The scroll returns at
              // this slot's pace, not on a timer.
              Menu.trace("panel.closeStart", {
                id: String(rowItem.itm?.id ?? ""), ms: rowItem.slotMotionMs,
                expanded: rowItem.expanded, info: rowItem.infoOpen
              })
              if (!rowItem.expanded && !rowItem.infoOpen)
                root.panel._beginPageClose(rowItem)
            }
          }
        }
      }

      // Grid twin of the list for layout:"grid" pages (MenuLib buildPage).
      // Shares the model - one rowsModel truth, two renderers - and rides
      // the same wholesale/incremental sync the list feeds from.
      GridList {
        id: grid

        visible: root.panel.gridMode
        anchors.fill: parent
        interactive: false
        // Mirror of the list's unbind above: while a list page shows, cell
        // delegates for its rows would instantiate here for nobody.
        model: root.panel.gridMode ? root.listModel : null
        clip: true
        keyNavigationEnabled: false
        isSelectable: index => root.panel.isSelectableIndex(index)
        cols: root.panel.gridCols
        firstSelectable: () => root.panel.firstSelectableIndex()
        lastSelectable: () => root.panel.lastSelectableIndex()
        // The grid renders the same row set through the same sync, so it
        // answers the same reveal question: a conditional cell glides on
        // a grid page exactly as a conditional row does on a list page.
        // The decision itself stays in the panel's sync plan, and the
        // card is unaffected either way - grid height is gridRows *
        // gridSide, pure model math, so no cell transition can reach it.
        syncAnimated: root.panel.syncAnimated

        cellWidth: root.panel.gridSide
        cellHeight: root.panel.gridSide
        boundsBehavior: Flickable.StopAtBounds

        // Declarative category headers: consecutive cells sharing a
        // section tag group under one full-width label. This build's
        // GridView ships without native sections, so headers ride in the
        // model as non-selectable slots (composeGridRows); GridCell
        // paints header/spacer slots accordingly.
        onCurrentIndexChanged: {
          root.panel.releaseSummonSeat()
          root.panel.track()
        }
        onMovingChanged: {
          // A drag/flick wins over an in-flight wrap sweep.
          if (grid.moving) grid.cancelSweep()
        }

        delegate: GridCell {
          sel: grid.currentIndex === index
        }
      }
    }

    // Dead center of the empty list box. Filter/search with no hits
    // shows the mode glyph above the copy (bar-island pattern):
    // scoped "/" filter -> filter-x + "No matches", global search ->
    // search-alert + "No results", both two-tone with a red indicator.
    // A truly empty page stays text-only.
    EmptyState {
      anchors.centerIn: parent
      width: Math.max(0, parent.width - 32)
      visible: (root.panel.gridMode ? grid.count : list.count) === 0 && Menu.open
      text: root.panel.searching ? "No results" : root.panel.scopedSearching ? "No matches" : "Empty page"
      iconName: {
        if (!root.panel.searching && !root.panel.scopedSearching) return ""
        if (root.panel.searching) return "search-alert"
        return "filter-x"
      }
      iconColorKey: "foreground_1"
      iconAccentKey: {
        if (!root.panel.searching && !root.panel.scopedSearching) return ""
        return "red"
      }
    }
  }
}
