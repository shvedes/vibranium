pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.features.clipboard
import qs.features.menu
import Vibranium.Common.Menu 1.0
import Vibranium.Common.Ui 1.0

// Keyboard routing, key-hold cadence and deferred query publishing for the
// menu card, split from MenuPanel along the input boundary. The panel owns
// all selection, focus and query state; this object owns the routing table
// vocabulary, the key-press dispatch, the +/- hold timers and the one
// outstanding field-publish latch. Every state write targets `panel`, so
// there is one writer per fact and no parallel store.
//
// The root Rectangle hosts the Keys handlers and onActiveFocusChanged; they
// forward straight here, and MenuPanel keeps thin forwarders under the same
// names so external probes and the Menu singleton are unchanged.
Item {
  id: root

  required property var panel
  required property var list
  required property var grid
  required property var focusCtrl
  required property var searchField

  // --- deferred query publishing ---

  // Single route for the search field's text edits. While the "/" scoped
  // filter is armed, edits narrow the CURRENT page; otherwise they drive
  // the global bundle search.
  // The query is published on the next event-loop turn, never from inside the
  // field's own text-change signal. Qt finishes a TextInput change
  // (QQuickTextInputPrivate::finishChange) and then evaluates the QML handlers
  // synchronously; a query published there reinstalls the row model and
  // remeasures the card inside that frame. That nested rebuild matches the
  // shape Qt 6.12's V4 has crashed on: sameValueZero on a freed string, via
  // the Map lookups the search and width passes do, while the query text is
  // still held by the change being finished. Deferring keeps the search out
  // of that frame; the field still echoes the key immediately and the results
  // land one turn later.
  //
  // ONE publish is owed at a time, and it carries the newest field text.
  // Queueing a fresh closure per keystroke let a burst stack full search and
  // install pipelines: Qt.callLater coalesces identical functions, but a
  // closure minted inside onFieldEdited is a new function every time. Each
  // pipeline re-ranks the hits, rebuilds every result row, remeasures the
  // width and restarts the card's height tween, so keys arriving faster than
  // that work finished made the lag grow with typing speed. The latch drops
  // superseded queries instead of installing them; the field keeps echoing
  // every key and the newest text lands as soon as the loop is free.
  property bool _fieldPublishPending: false
  property string _fieldPublishText: ""
  // The route is latched at edit time, not read at publish time: arming the
  // "/" filter can flip scopedActive while a publish is still owed, and the
  // pending text must not be applied to the other query.
  property bool _fieldPublishScoped: false

  // True when this call changed the applied query, so a caller that needs the
  // new row set (Enter) can re-drive itself once the install has landed.
  function _flushFieldPublish() {
    panel._fieldPublishPending = false
    const text = panel._fieldPublishText
    if (panel._fieldPublishScoped) {
      if (text === "") {
        if (!Menu.scopedActive && Menu.scopedQuery === "") return false
        Menu.clearScoped()
        return true
      }
      if (text === Menu.scopedQuery) return false
      // The arm owns the route, not the view: the first character reaches
      // the scoped query even though the projection is still the plain page.
      Menu.setScopedQuery(text)
      return true
    }
    if (text === Menu.query) return false
    Menu.setQuery(text)
    return true
  }

  function flushFieldPublish() {
    if (!panel._fieldPublishPending) return false
    return panel._flushFieldPublish()
  }

  function onFieldEdited(text) {
    panel._fieldPublishText = text
    panel._fieldPublishScoped = Menu.scopedActive
    const query = Menu.scopedActive ? Menu.scopedQuery : Menu.query
    // Only the first character of a mode and its erase are edges. Re-ranking
    // a live query lands on the next turn like before, but at most one apply
    // is outstanding no matter how many keys arrive in the meantime.
    if ((text === "") !== (query === "")) {
      // Hide only the frame the row set swaps. The restored card then grows
      // to the page while its content is already drawn: the resize is the
      // reveal, not a curtain held until the height has landed.
      // The fade's action reads the latch, so a key typed during the fade
      // replaces the text without stacking another publish.
      panel._fieldPublishPending = true
      panel.fadeModeChange(() => panel._flushFieldPublish())
      return
    }
    if (panel._fieldPublishPending) return
    panel._fieldPublishPending = true
    Qt.callLater(() => panel._flushFieldPublish())
  }

  function moveGridCell(step) { grid.moveCell(step) }

  function moveGridRow(step) { grid.moveRow(step) }

  // --- key-hold cadence and selection motion ---

  function stepCurrent(direction) {
    if (panel.gridMode) return
    const row = list.currentItem
    if (row && row.isGroup) {
      // +/- belongs to the focused child when it is a number or range, just
      // as it belongs to a page row of that type.
      const childRow = row._focusedChildRow ? row._focusedChildRow() : null
      if (childRow && childRow.hasStepper) {
        childRow.stepBy(direction)
        return
      }
      return
    }
    if (row && row.hasStepper) row.stepBy(direction)
  }

  // Holding +/- steps while the key stays down. The window's own key
  // auto-repeat is swallowed in the step route below and this one timer owns
  // the cadence, so the same hold behaves the same on every compositor and
  // the value moves while the key is down rather than in one jump on release.
  property int _stepDirection: 0

  Timer {
    id: stepHoldDelay

    interval: 320
    repeat: false
    onTriggered: stepHoldRepeat.start()
  }

  Timer {
    id: stepHoldRepeat

    interval: 50
    repeat: true
    onTriggered: if (panel._stepDirection !== 0) panel.stepCurrent(panel._stepDirection)
  }

  function beginStepHold(direction) {
    panel._stepDirection = direction
    stepHoldDelay.restart()
    stepHoldRepeat.stop()
  }

  function endStepHold() {
    panel._stepDirection = 0
    stepHoldDelay.stop()
    stepHoldRepeat.stop()
  }

  function moveSelection(direction, autoRepeat) {
    if (panel.gridMode) {
      panel.moveGridCell(direction)
      return
    }
    const prev = panel.currentRow()
    if (Menu.traceEnabled) {
      const c = prev && prev._focusedChildRow ? prev._focusedChildRow() : null
      Menu.trace("key.move", {
        dir: direction,
        row: prev ? String(prev.itm?.id ?? "") : "",
        dropdown: !!(prev && prev.dropdownOpen),
        expanded: !!(prev && prev.expanded),
        child: c ? String(c.itm?.id ?? "") : "",
        childExpanded: !!(c && c.expanded),
        childDropdown: !!(c && c.dropdownOpen)
      })
    }
    // An open dropdown consumes the arrows first.
    if (prev && prev.dropdownOpen && !prev.confirmOpen && prev.moveOption(direction)) return
    if (!list.move(direction, undefined, autoRepeat === true)) return
    // Leaving a row collapses whatever it had open (info bodies, dropdowns
    // and editors alike) - nothing trails the cursor. The seat tracks
    // live layout while the slots ease shut (follow retarget), so no
    // close-then-move sequencing is needed.
    const now = panel.currentRow()
    if (prev && now && prev !== now && prev.expanded) prev.collapse()
    panel.closeTrailingInfo()
  }

  // --- press dispatch ---

  // Key names the routing table understands, with their Qt codes. The
  // table is a plain.js library and may not name a Qt constant, so the
  // vocabulary lives here - once, and the reverse lookup is derived from
  // it so a name and its code cannot drift. A press whose code is not in
  // here routes nowhere, which is what a key the table has no case for
  // did before.
  readonly property var _keyCodes: ({
    left: Qt.Key_Left, right: Qt.Key_Right,
    up: Qt.Key_Up, down: Qt.Key_Down,
    tab: Qt.Key_Tab, backtab: Qt.Key_Backtab,
    home: Qt.Key_Home, endKey: Qt.Key_End,
    pageUp: Qt.Key_PageUp, pageDown: Qt.Key_PageDown,
    escape: Qt.Key_Escape, space: Qt.Key_Space,
    backspace: Qt.Key_Backspace, deleteKey: Qt.Key_Delete,
    returnKey: Qt.Key_Return, enterKey: Qt.Key_Enter,
    plus: Qt.Key_Plus, equal: Qt.Key_Equal,
    minus: Qt.Key_Minus, underscore: Qt.Key_Underscore,
    keyI: Qt.Key_I, keyF: Qt.Key_F, keyD: Qt.Key_D
  })

  readonly property var _keyNames: {
    const byCode = ({})
    for (const name in panel._keyCodes) byCode[panel._keyCodes[name]] = name
    return byCode
  }

  // What the routing table gets to look at, and nothing more.
  //
  // The three row-derived fields are getters, not values: the staged
  // confirmation probe reaches a provider callback, and reading it for
  // every keystroke would spend one on a decision only Delete reads. The
  // cursor row itself is read at most once per press, and only on the
  // routes that name it.
  function keyRouteCtx(event) {
    let row = null
    let rowRead = false
    const cur = () => {
      if (!rowRead) {
        row = panel.currentRow()
        rowRead = true
      }
      return row
    }
    return {
      key: panel._keyNames[event.key] || "",
      ctrl: (event.modifiers & Qt.ControlModifier) !== 0,
      meta: (event.modifiers & Qt.MetaModifier) !== 0,
      mode: panel.mode,
      grid: panel.gridMode,
      field: searchField.focused === true,
      text: event.text,
      // A group's inline editor lives on the focused child, not on the
      // page row the cursor sits on. Without this the child's caret keys
      // route as menu navigation and Tab can leave the open editor.
      get editor() {
        const r = cur()
        if (!r) return false
        if (r.editorOpen === true) return true
        const c = typeof r._focusedChildRow === "function" ? r._focusedChildRow() : null
        return !!c && c.editorOpen === true
      },
      get del() {
        const r = panel.focusedRow()
        return !!r && !!r.itm && typeof r.itm.delCommand === "string"
          && r.itm.delCommand !== ""
      },
      get confirm() {
        const r = cur()
        return !!r && Menu.confirmFor(r.itm) !== null
      },
      // True for every dropdown that is NOT an option/group selector: those
      // keep their arrows (optionOrStep); everything else swallows them.
      get dropdown() {
        let r = cur()
        while (r) {
          if (r.dropdownOpen !== true)
            return r.expanded === true || r.descInSlot === true || r._shellClosing === true
          r = r.isGroup ? r._focusedChildRow() : null
        }
        return false
      }
    }
  }

  // Single key route for both modes. The routing table decides which
  // effect a press takes; this dispatches it. Every delegate read, cursor
  // write and focus grab is below - the table above it takes state, never
  // an item, so focus ownership stays entirely in this file.
  function handleKey(event) {
    // Ctrl-V pastes the clipboard into the query from the list. The field has
    // no caret there, so the native paste never sees the key; pasting lands
    // through the field's own pipeline and then takes the caret, so the next
    // keystroke extends the pasted query instead of replacing it.
    if (PanelKeys.pasteRoute(event.key, event.modifiers, Qt)) {
      // An open editor owns the key even when its own paste declined it (a
      // validator refused the paste): routing it into the query would pull
      // the filter's focus off the editor mid-edit - the same rule that makes
      // a letter the editor refused a swallow rather than a query key.
      const row = panel.currentRow()
      if (row && row.editorOpen === true) { event.accepted = true; return }
      if (panel.searchField.pasteText(Clipboard.history)) focusCtrl.grabFilter()
      event.accepted = true
      return
    }
    if (Menu.traceEnabled) {
      const ctx = panel.keyRouteCtx(event)
      Menu.trace("key.route", {
        key: ctx.key, editor: ctx.editor, field: ctx.field, mode: ctx.mode,
        row: panel.currentRow() ? String(panel.currentRow().itm?.id ?? "") : "",
        route: (MenuLib.keyRoute(ctx) || {}).name || ""
      })
    }
    const r = MenuLib.keyRoute(panel.keyRouteCtx(event))
    if (r === null) return
    // Any other key ends a held +/- before it is dispatched: a hold must not
    // keep stepping behind navigation or a commit.
    if (r.name !== "step" && panel._stepDirection !== 0) panel.endStepHold()
    const arg = r.arg
    switch (r.name) {
      case "info":
        panel.toggleInfoCurrent()
        break
      case "filter":
        focusCtrl.grabFilter()
        break
      // A cell with no forget command leaves the key alone, so a Delete
      // on a read-only grid page still does nothing instead of closing.
      case "forget":
        if (panel.forgetCurrent()) event.accepted = true
        return
      case "cell":
        panel.moveGridCell(arg)
        break
      case "gridRow":
        panel.moveGridRow(arg)
        break
      // The caret, an editor or a blocking dropdown owns the key. Say so:
      // leaving it unaccepted lets Tab walk focus out of the open dialog.
      case "swallow":
        event.accepted = true
        break
      case "delete": {
        const drow = panel.focusedRow()
        if (drow) drow.requestDelete()
        break
      }
      case "confirm":
        panel.activateCurrent(false)
        break
      case "activate":
        panel.activateCurrent(event.modifiers & Qt.ShiftModifier)
        break
      case "activateNoShift":
        panel.activateCurrent(false)
        break
      case "move":
        panel.moveSelection(arg, event.isAutoRepeat === true)
        break
      case "step":
        // One step per physical press; the two timers above repeat it while
        // the key is down. Compositor auto-repeat is swallowed so it cannot
        // double the cadence on platforms that deliver it.
        event.accepted = true
        if (event.isAutoRepeat === true) return
        panel.stepCurrent(arg)
        panel.beginStepHold(arg)
        break
      // An open dropdown takes the side arrow first; a numeric row
      // behind it steps.
      case "optionOrStep": {
        const row = panel.currentRow()
        if (row && row.dropdownOpen && !row.confirmOpen
          && row.moveOption(arg * row.optionColumnStride)) {
          event.accepted = true
          return
        }
        panel.stepCurrent(arg)
        break
      }
      case "escape":
        panel.escapeChain()
        break
      case "end":
        panel.jumpEnd(arg)
        break
      case "scoped":
        // "/" arms the in-page quick-filter: focus the box and trim the
        // CURRENT page's rows. The trigger itself is not part of the
        // query.
        // Arming an empty filter projects the same rows: no content changes,
        // so nothing fades. The first character is the edge that does.
        Menu.beginScoped()
        searchField.text = ""
        focusCtrl.grabFilter()
        break
      case "query":
        // Pages that declare filterDefault narrow themselves instead of
        // searching the bundle: arm the scoped filter on the first
        // keystroke. onFieldEdited already routes edits by scopedActive,
        // so arming here covers every entry path with no lifecycle of its
        // own (close resets it like a manual "/" arm).
        if (!Menu.scopedActive) {
          const pg = Menu.pageById(Menu.frame ? Menu.frame.id : "")
          if (pg && pg.filterDefault === true) Menu.beginScoped()
        }
        // Apply the key the way the field WOULD have, rather than assuming
        // the field is empty. Reaching this route means list mode, and list
        // mode does not mean the field is blank: `PanelFocus.grabFilter`
        // declares the mode only once the field reports focus, so a press
        // that arrives before the compositor has granted keyboard focus
        // leaves the mode at "list" with the character already in the field.
        // Replacing the field's text with the bare key on the next press
        // threw the earlier one away, so a word typed into that window came
        // out as its last letter - the search looked like it needed several
        // characters before it took. `type` is the field's own pipeline, so
        // the query is set by the same `edited` signal every other keystroke
        // uses, and the caret ends up where the field would have put it.
        searchField.type(searchField.text + arg)
        focusCtrl.grabFilter()
        break
      // The switch named this key and a guard declined it: the field
      // keeps it, so it goes through unclaimed.
      default:
        return
    }
    event.accepted = true
  }
}
