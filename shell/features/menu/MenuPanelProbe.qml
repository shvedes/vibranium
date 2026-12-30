pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.features.menu
import Vibranium.Common.Ui 1.0

// Ground truth sampler for `menu probe`, split from MenuPanel along the
// diagnostic-read boundary. Reads live panel state and delegate geometry on
// demand only - a function, never a binding, so a cursor move or geometry
// tick does not re-evaluate this record. MenuPanel forwards probeSnapshot
// under its existing name, so the debug IPC and probe tests keep their
// contract and no parallel state is introduced.
Item {
  id: root

  required property var panel
  required property var list
  required property var grid
  required property var listBox
  required property var filterBar
  required property var pageHost
  required property var searchField


  // Ground truth for `menu probe`. A function, not a binding: the IPC
  // call is the only reader, so nothing should re-evaluate this on every
  // cursor move or geometry tick.
  function probeSnapshot() {
    const row = list.currentItem
    const gv = row && row.isGroup ? row._groupView : null
    const cr = row && row._focusedChildRow ? row._focusedChildRow() : null
    const ir = cr && cr._focusedChildRow ? cr._focusedChildRow() : null
    const dr = ir && ir._focusedChildRow ? ir._focusedChildRow() : null
    const igv = cr && cr._groupView ? cr._groupView : null
    const next = list && list.currentIndex >= 0
      ? list.itemAtIndex(list.currentIndex + 1) : null
    // The ghost is shell-painted inside InputField and already carries an
    // objectName, so the probe need not add a property to the shared field.
    let ghostOpacity = -1
    const fieldKids = searchField.children
    for (let i = 0; i < fieldKids.length; ++i) {
      if (fieldKids[i].objectName === "ghost") {
        ghostOpacity = Math.round(fieldKids[i].opacity * 1000) / 1000
        break
      }
    }
    const opts = cr && cr.optionList ? cr.optionList : []
    const optVal = cr && cr.st && cr.st.value !== undefined
      ? String(cr.st.value) : ""
    return JSON.stringify({
      nextRowY: next ? Math.round(next.y * 10) / 10 : -1,
      rowBottom: row ? Math.round((row.y + row.height) * 10) / 10 : -1,
      autoRevealIndex: list.autoRevealIndex,
      contentY: list.contentY,
      page: panel.currentPageId,
      searching: panel.searching,
      query: Menu.query,
      mode: panel.mode,
      layout: panel.gridMode ? "grid" : "list",
      index: panel.gridMode ? grid.currentIndex : list.currentIndex,
      count: panel.gridMode ? grid.count : list.count,
      hlY: !panel.gridMode && list.highlightItem ? Math.round(list.highlightItem.y) : -1,
      hlH: !panel.gridMode && list.highlightItem ? Math.round(list.highlightItem.height) : -1,
      hlW: !panel.gridMode && list.highlightItem ? Math.round(list.highlightItem.width) : -1,
      hlVisible: !panel.gridMode && list.highlightItem ? list.highlightItem.visible : false,
      // Motion-gate ground truth for headless wrap diagnosis: which term
      // of highlightMotion is false, and what the highlight would do.
      hlMoveMs: panel.gridMode ? grid.highlightMoveDuration : list.highlightMoveDuration,
      hlMotion: panel.gridMode ? grid.highlightMotion : list.highlightMotion,
      swapping: panel._swapping,
      animsOn: MotionPolicy.enabled,
      // Row-sync ground truth: the flag the add/remove transitions read,
      // and why the plan answered the way it did. A blocker naming
      // "wide-projection" means the row set changed and the install was
      // still wholesale; "ranked-projection" means a search re-rank
      // installed incrementally with the row motion held off.
      syncAnimated: panel.syncAnimated,
      syncIntent: panel._lastSyncPlan ? panel._lastSyncPlan.intent : "",
      syncBlocker: panel._lastSyncPlan ? panel._lastSyncPlan.blocker : "",
      gridCols: panel.gridCols,
      gridCell: panel.gridSide,
      searchFocused: searchField.focused,
      // Result-handoff ground truth: the one progress value and the four
      // presentations derived from it, sampled together for frame-level
      // assertions that they cannot drift into separate tweens.
      handoff: Math.round(panel.handoff * 1000) / 1000,
      handoffActive: panel.handoffActive,
      pageOpacity: Math.round(pageHost.opacity * 1000) / 1000,
      textOpacity: Math.round(searchField.input.opacity * 1000) / 1000,
      fieldHandoff: Math.round(searchField.handoff * 1000) / 1000,
      fieldBorder: String(searchField.border.color),
      ghostOpacity: ghostOpacity,
      rowType: row ? row.ptype : "",
      rowLabel: row && row.itm ? String(row.itm.label ?? "") : "",
      expanded: row ? row.expanded === true : false,
      dropdownOpen: row ? row.dropdownOpen === true : false,
      editorOpen: row ? row.editorOpen === true : false,
      infoOpen: row ? row.infoOpen === true : false,
      optionIndex: row ? row.optionIndex : -1,
      subText: row ? row.subText : "",
      value: row && row.st ? String(row.st.value ?? "") : "",
      displayValue: row ? String(row.numericDisplay ?? "") : "",
      toggleOn: row ? !!row.toggleOn : false,
      stChecked: row && row.st ? !!row.st.checked : false,
      timerActive: row ? Menu.confirmFor(row.itm) !== null : false,
      timerFormatted: row ? String(row.numericDisplay ?? "") : "",
      labelWidth: row ? row.labelWidth : 0,
      // The cursor row's elision verdict: its label column against what its
      // label and sub line need. True means the card is too narrow for this
      // row's text, which is what a wrong width pass looks like from here.
      textElided: row ? row.textElided : false,
      labelNeeded: row ? row.labelNeeded : 0,
      // 1 unless the card is mid-width, in which case it is how much of the
      // row's copy fits right now (the reveal the glide rides).
      textReveal: row ? row.textReveal : 1,
      descSlotH: row ? row.descSlotH : 0,
      width: panel.width,
      // The measurement the width rule is handed: the widest row on this
      // page, shaped from real font metrics. `width` above is this clamped
      // to the viewport, so the two differ exactly by that clamp.
      contentW: panel.contentW,
      widthSettling: panel.widthSettling,
      slotsOpen: panel.expansionNeedH > 0,
      // What the open slot did to the card: -1 means the list scrolls the
      // dropdown into view and the card stands still, a height means the card
      // grew to carry it.
      revealNeedH: list.revealNeedH,
      grownListH: panel.growForSlot(panel.listRegionH),
      // Scroll-breakdown ground truth: where the view stands, what it
      // thinks the content is, and what bound the last seat was held to.
      // `blank` > 0 is trailing empty space under the last row - the
      // signature of a seat that landed past the real content.
      contentH: list.contentHeight,
      tableTotal: list.tableTotal(),
      tableMaxY: list.tableMaxY(),
      blank: list.contentY + list.height - list.contentHeight,
      growthH: list.growthH,
      rowTop: list.rowTop(list.autoRevealIndex),
      claimH: panel._claimListH,
      slotRegionH: panel._slotRegionH,
      committedH: panel._committedListH,
      rowsMoving: panel._rowsMoving,
      fitPending: panel._fitPending,
      transition: panel._transitionActive,
      geom: {
        padTop: filterBar.y,
        filterY: filterBar.y,
        filterH: filterBar.height,
        listY: listBox.y,
        filterToListGap: listBox.y - (filterBar.y + filterBar.height),
        listH: listBox.height,
        cardH: panel.height,
        gridY: panel.gridMode ? grid.contentY : -1
      },
      // Which constraint set the resting size, and what the ten-row cap
      // would have asked for on its own. `rowPolicyBound` true alongside a
      // non-zero `pageMaxHeight` means a page ceiling pre-empted the row
      // policy - the failure mode that had three undeclared constants behind
      // it, and the reason this is on the probe rather than in a comment
      // only.
      tenRowH: panel._tenRowH,
      rowPolicyBound: panel.rowPolicyBound,
      pageMaxHeight: panel.pageMaxHeight,
      // Nested group child motion, for live glide/settle diagnosis.
      rowH: row ? Math.round(row.height * 10) / 10 : 0,
      rowSettledH: row ? Math.round(row.settledHeight * 10) / 10 : 0,
      rowExpandSlotH: row ? Math.round(row.expandSlotH * 10) / 10 : 0,
      rowDescSlotH: row ? Math.round(row.descSlotH * 10) / 10 : 0,
      grpImplicitH: gv ? Math.round(gv.implicitHeight * 10) / 10 : 0,
      grpHeight: gv ? Math.round(gv.height * 10) / 10 : 0,
      grpColH: gv && gv.groupCol ? Math.round(gv.groupCol.height * 10) / 10 : 0,
      // In-dropdown scrolloff ground truth. `capped` is the decision to stop
      // growing the row and scroll behind the clipped box; `scrollY` is the
      // column's live translation. A long group must show capped true, a
      // scrollY that changes with the cursor, and a bar that stays in view.
      slotCeilingH: list.slotCeilingH,
      grpCeilingH: gv ? Math.round(gv.ceilingH * 10) / 10 : -1,
      grpNaturalH: gv ? Math.round(gv.naturalH * 10) / 10 : -1,
      grpViewportH: gv ? Math.round(gv.viewportH * 10) / 10 : -1,
      grpCapped: gv ? gv.capped : false,
      grpScrollY: gv ? Math.round(gv.scrollY() * 10) / 10 : -1,
      grpFadeTop: gv ? gv.moreAbove : false,
      grpFadeBottom: gv ? gv.moreBelow : false,
      grpFadeTopOpacity: gv && gv.fadeTop ? Math.round(gv.fadeTop.opacity * 100) / 100 : -1,
      grpFadeBottomOpacity: gv && gv.fadeBottom
        ? Math.round(gv.fadeBottom.opacity * 100) / 100 : -1,
      // Same ground truth one level down, for a nested group dropdown.
      innerGroupScrollY: igv ? Math.round(igv.scrollY() * 10) / 10 : -1,
      innerGroupViewportH: igv ? Math.round(igv.viewportH * 10) / 10 : -1,
      innerGroupNaturalH: igv ? Math.round(igv.naturalH * 10) / 10 : -1,
      innerGroupCapped: igv ? igv.capped : false,
      innerGroupChildIndex: igv && cr ? cr.childIndex : -1,
      grpChildCount: gv && gv.childrenRepeater ? gv.childrenRepeater.count : 0,
      childIndex: gv ? row.childIndex : -1,
      childLabel: cr && cr.itm ? String(cr.itm.label ?? "") : "",
      childLabelW: cr ? Math.round(cr.labelWidth * 10) / 10 : -1,
      childLabelNeeded: cr ? Math.round(cr.labelNeeded * 10) / 10 : -1,
      childElided: cr ? cr.textElided : false,
      childValueW: cr && cr.debugValueText ? Math.round(cr.debugValueText.width * 10) / 10 : -1,
      childValueTextW: cr && cr.debugValueText
        ? Math.round(cr.debugValueText.implicitWidth * 10) / 10 : -1,
      childValueX: cr && cr.debugValueText ? Math.round(cr.debugValueText.x * 10) / 10 : -1,
      childUnit: cr && cr.itm ? String(cr.itm.unit ?? "") : "",
      childSlotMs: cr ? cr.slotMotionMs : 0,
      guardDisabledKeys: Object.keys(Menu.guardDisabled).join("|"),
      childUid: cr && cr.itm ? String(cr.itm.uid ?? "") : "",
      childGuardDisabled: cr && cr.itm ? Menu.guardDisabled[String(cr.itm.uid ?? "")] : null,
      childModelSelectable: cr && cr.itm ? cr.itm.selectable : null,
      childDisabled: cr && cr.itm ? Menu.isDisabled(cr.itm) : false,
      childUnavailable: cr && cr.itm ? Menu.isUnavailable(cr.itm) : false,
      childSelectable: cr ? cr.selectable === true : false,
      childEnabled: cr ? cr.enabled === true : false,
      childActive: cr && cr.itm ? String(cr.itm.active ?? "") : "",
      childType: cr ? cr.ptype : "",
      childOptionCount: cr ? cr.optionCount : -1,
      childOptionIndex: cr ? cr.optionIndex : -1,
      childChosenIndex: cr ? cr.chosenIndex : -1,
      childOptions: JSON.stringify(opts.map(function(o, i) {
        return { i: i, label: String((o && o.label) ?? ""),
          value: String((o && o.value) ?? ""),
          chosen: String((o && o.value) ?? "") === optVal }
      })),
      childExpanded: cr ? cr.expanded === true : false,
      childIsGroup: cr ? cr.isGroup === true : false,
      childDropdownOpen: cr ? cr.dropdownOpen === true : false,
      childIndexInner: cr ? cr.childIndex : -1,
      childGroupKids: cr && cr.groupChildren ? cr.groupChildren.length : 0,
      deepIdx: dr ? dr.childIndex : -1,
      deepLabel: dr && dr.itm ? String(dr.itm.label ?? "") : "",
      deepExpanded: dr ? dr.expanded === true : false,
      innerIdx: ir ? ir.childIndex : -1,
      innerLabel: ir && ir.itm ? String(ir.itm.label ?? "") : "",
      innerExpanded: ir ? ir.expanded === true : false,
      innerExpandH: ir ? Math.round(ir.expandSlotH * 10) / 10 : -1,
      innerSlotY: ir ? Math.round(ir.debugSlotY * 10) / 10 : -1,
      innerSlotH: ir ? Math.round(ir.debugSlotH * 10) / 10 : -1,
      innerMainBottom: ir && ir.debugMainLine
        ? Math.round((ir.debugMainLine.y + ir.debugMainLine.height) * 10) / 10 : -1,
      innerNestedBarH: ir ? Math.round(ir.nestedBarH * 10) / 10 : -1,
      innerFocusBarY: igv && igv.focusBar ? Math.round(igv.focusBar.y * 10) / 10 : -1,
      innerFocusBarH: igv && igv.focusBar ? Math.round(igv.focusBar.height * 10) / 10 : -1,
      innerGroupH: igv ? Math.round(igv.height * 10) / 10 : -1,
      innerGroupImplicit: igv ? Math.round(igv.implicitHeight * 10) / 10 : -1,
      innerColH: igv && igv.groupCol ? Math.round(igv.groupCol.height * 10) / 10 : -1,
      innerRowY: ir ? Math.round(ir.y * 10) / 10 : -1,
      innerEditorH: ir ? Math.round(ir.debugEditorH * 10) / 10 : -1,
      innerSlotMs: ir ? ir.slotMotionMs : 0,
      innerBarH: igv ? Math.round(igv.focusBarH * 10) / 10 : -1,
      innerBox: igv ? Math.round(igv.boxNeed * 10) / 10 : -1,
      childDescH: cr ? Math.round(cr.descSlotH * 10) / 10 : 0,
      childExpandH: cr ? Math.round(cr.expandSlotH * 10) / 10 : 0,
      childFlowIdx: cr && cr.isFlow ? cr.flowIndex : -1,
      childBuilds: cr ? cr.debugExpBuilds : -1,
      childGhostLabels: cr ? cr.debugGhostLabels : "",
      pushProg: gv ? Math.round(gv.pushProgress * 1000) / 1000 : -1,
      boxTarget: gv ? Math.round(gv.boxTarget * 10) / 10 : -1,
      curY: list.currentItem ? Math.round(list.currentItem.y * 10) / 10 : -1,
      curH: list.currentItem ? Math.round(list.currentItem.height * 10) / 10 : -1,
      childMainBottom: cr && cr.debugMainLine
        ? Math.round((cr.debugMainLine.y + cr.debugMainLine.height) * 10) / 10 : -1,
      childSlotY: cr ? Math.round(cr.debugSlotY * 10) / 10 : -1,
      childSlotH: cr ? Math.round(cr.debugSlotH * 10) / 10 : -1,
      childEditorH: cr ? Math.round(cr.debugEditorH * 10) / 10 : -1,
      grpBarY: gv && gv.focusBar ? Math.round(gv.focusBar.y * 10) / 10 : -1,
      grpBarH: gv && gv.focusBar ? Math.round(gv.focusBar.height * 10) / 10 : -1,
      grpBarOpacity: gv && gv.focusBar
        ? Math.round(gv.focusBar.opacity * 100) / 100 : -1,
      grpBarVisible: gv && gv.focusBar ? gv.focusBar.visible : false,
      grpColY: gv && gv.groupCol ? Math.round(gv.groupCol.y * 10) / 10 : -1,
      focusRestH: gv ? Math.round(gv.focusRestH * 10) / 10 : 0,
      focusBarH: gv ? Math.round(gv.focusBarH * 10) / 10 : 0,
      liveExtra: gv ? Math.round(gv.liveExtra * 10) / 10 : 0,
      topHalf: gv ? gv.topHalf : false,
      pushUp: gv ? Math.round(gv.pushUp * 10) / 10 : 0,
      roomAbove: gv ? Math.round(gv.roomAbove * 10) / 10 : 0,
      roomBelow: gv ? Math.round(gv.roomBelow * 10) / 10 : 0,
      overflow: gv ? Math.round(gv.overflow * 10) / 10 : 0,
      boxNeed: gv ? Math.round(gv.boxNeed * 10) / 10 : 0,
      animRunning: list.debugAnimRunning,
      sweepMs: list.debugSweepMs,
      pursuitIdx: list.debugPursuitIdx,
      followIdx: list.debugFollowIdx,
      seatsInstant: list.debugSeatsInstant,
      hlResizeMs: list.highlightResizeDuration,
      // Spawn verdict for the last summon: whether the card was born at its
      // own size or opened wearing the previous menu's box. `carried` true is
      // the regression this whole record exists to catch.
      spawn: panel.probeSpawn()
    })
  }
}
