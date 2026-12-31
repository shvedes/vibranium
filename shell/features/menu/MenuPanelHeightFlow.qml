pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.features.menu
import Vibranium.Common.Core 1.0
import Vibranium.Common.Ui 1.0

// Page transition and height trajectory state machine for the menu card,
// split from MenuPanel along the sizing/transition boundary. This object is
// the single owner of transition generations, fit latches and the one card
// height tween (heightAnim); MenuPanel aliases every property and forwards the
// same function names, so row sync, install, keyboard routing, probes and the
// Menu singleton see one state store with unchanged contracts.
//
// Per-frame invariant: the card and the viewport read the same height
// (_animatedListH during a transition, renderedListH otherwise), and a
// superseded generation never commits a stale size or releases the show gate.
Item {
  id: root

  required property var panel
  required property var listBox
  required property var pageHost
  required property var rowsMotionTimer
  required property var list
  required property bool shown
  required property bool _everShown
  required property bool searching
  required property bool scopedSearching
  required property bool _modeRestoreFitOwned
  required property bool _handoffReveal
  required property bool _scopedReturnOpen
  required property var _resultReveal
  required property var _spawnArmed
  required property real _spawnSettledH
  required property real regionChromeH
  required property real renderedListH
  required property real screenMaxListH
  required property real cappedAvailH
  required property real availListH
  required property real _slotRegionH
  required property real _claimListH
  required property real _widthNow
  required property real widthTarget
  required property real _pageSlideOpacity
  required property bool gridMode
  required property var rowsModel
  required property var installedPage
  required property bool _rowsMoving

  // --- transition and fit state ---

  property real _latchedListH: -1
  property bool _fitPending: false
  // The page transition that owned the fit when it was armed. _resolveFit
  // refuses a fit whose transition generation has moved on; the fit is now
  // committed from a reactive edge rather than a closure that captured this.
  property int _fitTransGen: -1
  property int _fitGen: 0
  // Height the card showed before a row-set projection replaced the model.
  // The model is published before the fit is armed, so _currentListH can no
  // longer see that height by the time _startHeightTransition runs.
  property real _fitFromH: -1
  property int _transitionGen: 0
  property bool _transitionActive: false
  // True while the transition in flight is a summon rather than a navigation.
  // The two are sized from opposite answers: a navigation glides from the
  // height the user can see, a summon has no card on screen yet and is born
  // at the height its own row set implies. Cleared wherever _transitionActive
  // is, so it is exactly "the spawn owns the card right now".
  property bool _summoning: false
  // From a summon's begin until a transition finish settles the spawn.
  // _summoning alone cannot mark the whole spawn: the root/target
  // publishes begin follow-up transitions that clear it while the
  // summoned page's own publish is still owed.
  property bool _summonSpawnPending: false
  // A navigation chosen while the opening layout is still settling. The show
  // gate suppresses the spawn's own fit; it must not suppress this resize.
  property bool _navInGate: false
  property bool _heightAnimating: false
  // The height the transition in flight latched as its starting point.
  // Written by beginPageTransition and by both branches of
  // _startHeightTransition/finishHeightTransition.
  //
  property real _committedListH: -1
  property real _animatedListH: -1
  property real _heightTargetH: -1
  property int _heightAnimGen: -1
  // An expanded row restored from a search projection owns the resize through
  // its live slot height. The search card's height is the floor until that row
  // arrives; a resting-page fit must not tween underneath its unfold.
  property real _restoreSlotStartH: -1
  property bool _searchReturnOpen: false
  property int _pendingSlideDepth: -1
  readonly property real exactListH: root._latchedListH

  function _restingFallbackH() {
    if (root._committedListH >= 0) {
      if (root._committedListH > 0)
        return Math.min(root._committedListH, root.screenMaxListH)
    }
    return panel.snappedListH(root.cappedAvailH)
  }

  function _currentListH() {
    if (root._resultReveal) return root.renderedListH
    if ((root._transitionActive || root._heightAnimating)
      && root._animatedListH > 0) return root._animatedListH
    // The size actually on screen, which an open slot has changed. A page
    // transition freezes here so the new page glides from the height the
    // user can see; reading the resting size instead (as this did) made
    // navigating away from a page with an open dropdown jump.
    if (root._slotRegionH > 0) return root._slotRegionH
    if (root._claimListH > 0) return root._claimListH
    if (root._committedListH > 0) return root._committedListH
    if (root._animatedListH > 0) return root._animatedListH
    return root._restingFallbackH()
  }

  function _invalidatePageCallbacks() {
    root._transitionGen++
    panel._clearResultReveal()
    root._fitGen++
    root._fitPending = false
    panel._quiesceDisarm()
    root._heightAnimating = false
    root._heightTargetH = -1
    root._heightAnimGen = -1
    root._transitionActive = false
    root._summoning = false
    root._navInGate = false
    // A row glide the surface no longer shows must not hold the fit shut
    // on the next summon.
    root.panel._rowsMoving = false
    root.rowsMotionTimer.stop()
    root._pendingSlideDepth = -1
    root._animatedListH = -1
    root._restoreSlotStartH = -1
    root._searchReturnOpen = false
    root.panel._scopedReturnOpen = false
    root.panel._modeRestoreFitOwned = false
    // The resting size this surface was showing when it closed, and the
    // measurement that produced it, describe the menu that was open. Carried
    // into the next summon they are what a freshly spawned card sized itself
    // from: it painted the previous menu's box through the open fade and
    // snapped to the summoned page's own height a few frames in. The next
    // summon measures its own.
    root._committedListH = -1
    root._latchedListH = -1
    heightTween.stop()
    panel.slideAnim.stop()
    // The slot region belongs to a row of the page being left, so it is
    // released with everything else here. Left in place it would keep
    // overriding the new page's size, which is the empty gap under a short
    // submenu.
    panel._releaseSlotRegion()
    Menu.trace("panel.clear", { site: "pageExit", auto: root.list.autoRevealIndex })
    root.list.autoRevealIndex = -1
    root.list.suspendFollow()
    pageHost.x = 0
    root.panel._pageSlideOpacity = 1
  }

  function beginPageTransition(summon) {
    root.panel._handoffReveal = false
    const gen = ++root._transitionGen
    // The place owed to the page being left: it belongs to the row set that
    // page had, and the page on screen now is a different one. The new
    // page's restore arms its own.
    panel._placeIdx = -1
    // A summon claims the marker, and only a summon does. A page navigation
    // that lands inside the opening window is a new intent from the user, not
    // a continuation of the spawn: it takes the visible height as its hold
    // and escapes the show gate (see _startHeightTransition).
    root._summoning = summon === true
    if (summon === true) root._summonSpawnPending = true
    // The summon's own page assignment also lands here, at the depth the open
    // just claimed. A deeper stack is a page the user pushed, so its resize
    // must animate even though the opening layout has not settled yet.
    if (summon === false && !root.shown
      && Menu.stack.length > Math.max(0, listBox.lastDepth))
      root._navInGate = true
    // Armed on the summon edge only: a navigation mid-flight is not a spawn
    // and has no inherited size to be measured against.
    if (summon === true) panel._armSpawnProbe()
    root._fitGen++
    root._fitPending = false
    // Freeze at the size the card is actually showing. The read has to
    // come before the animating flag is dropped, because _currentListH
    // answers from the last committed resting size once it is - a
    // navigation landing on a content-driven tween in flight would
    // otherwise snap the card back to where that tween started.
    //
    // A summon freezes nothing: there is no card on screen to read a size
    // off, so the read hands back the box of the menu that was open before
    // this one and the height chain holds that number through the open
    // fade - a long menu's height painted into a short menu's spawn, then
    // snapped to the summoned page's own size once the fit landed. The
    // summoned row set is the only size a spawn has; modelListH answers
    // from it.
    const held = root._summoning ? -1 : Math.max(0, root._currentListH())
    root._heightAnimating = false
    root._heightTargetH = -1
    root._heightAnimGen = -1
    heightTween.stop()
    panel.slideAnim.stop()
    root._animatedListH = held
    // The hold has captured whatever the card is showing, open slot included,
    // so the claim about the page being left can go: the transition owns the
    // size from here and the region would only fight it.
    panel._clearResultReveal()
    panel._releaseSlotRegion()
    root._transitionActive = true
    root._pendingSlideDepth = Menu.stack.length
    pageHost.x = 0
    root.panel._pageSlideOpacity = 0
    if (summon === true) listBox.lastDepth = Menu.stack.length
    return gen
  }

  function _finishPageTransition(gen) {
    if (gen !== root._transitionGen || !root._transitionActive
      || root._fitPending || root._heightAnimating) return
    const wasSummoning = root._summoning
    const wasSpawnPending = root._summonSpawnPending
    // A summon composes root-first: this finish can belong to the root
    // publish while the summoned page's own publish is still owed (the
    // installed page is not the frame page yet). Settling size or the
    // gate here would resize to the root measure and release the gate
    // onto it, then resize again at the target publish — the spawn must
    // settle once, at the target's finish. Deferring keeps the spawn
    // pending and the gate shut; the target publish's transition (or
    // this same finish, when the frame already matches) settles.
    const spawnOwed = root._summonSpawnPending && root.installedPage && Menu.frame
      && root.installedPage.id !== Menu.frame.id
    if (!spawnOwed) root._summonSpawnPending = false
    const depth = root._pendingSlideDepth
    root._transitionActive = false
    root._summoning = false
    root._navInGate = false
    // The transition's end is where the card owns its final size, so it is
    // also where the spawn probe's window closes. A spawn that never got
    // here did not settle - a close landed inside the fit - and keeping
    // `armed` would have the next unrelated height change report as its
    // first frame.
    if (root._spawnArmed) {
      root.panel._spawnSettledH = root.regionChromeH + root.renderedListH
      root.panel._spawnArmed = false
    }
    root._pendingSlideDepth = -1
    // The transition owned the size until now. A summon settles both axes
    // by snap, still behind the gate: the card is born at the summoned
    // page's measure with no tween across the opening fade (width was
    // frozen through the publishes above, so this is its first move). A
    // navigation releases the gate and tweens both axes once, together,
    // from the held size to the destination the fit recorded.
    if (spawnOwed) {
      // Settling deferred to the target publish's finish (above).
    } else if (wasSummoning || wasSpawnPending) {
      // Snap, never tween: the gate-shut fits already landed the card at
      // this height, and _startHeightTransition would read the committed
      // (previous page) height as its start, rewinding _animatedListH
      // there and tweening back — a visible resize during the fade-in.
      if (root._heightTargetH >= 0) {
        root._heightAnimating = false
        heightTween.stop()
        root._animatedListH = root._heightTargetH
        root._committedListH = root._heightTargetH
      }
      panel.widthAnimHandle.stop()
      root.panel._widthNow = root.widthTarget
      if (Menu.open && !root.shown) {
        root.panel.shown = true
        root.panel._everShown = true
        panel.showGateTimer.stop()
      }
    } else {
      if (Menu.open && !root.shown) {
        root.panel.shown = true
        root.panel._everShown = true
        panel.showGateTimer.stop()
      }
      if (root._heightTargetH >= 0)
        root._startHeightTransition(root._heightTargetH, -1)
      panel._syncWidth()
    }
    if (Menu.open && depth >= 0) listBox.slideFor(depth, gen)
    // The card owns its final size now, and so does the viewport the rows
    // sit in: the place the follow policy puts the focused row in can be
    // named for real.
    panel._placeFocusedRow()
  }

  // One height tween with two owners. `gen` is the page transition that
  // owns the card, or -1 for a content-driven resize (a conditional
  // reveal, a search filter) that has no transition to finish. A resize
  // the model requested is no different from one requested by user input, and it
  // is the one that repeats under the cursor, so it rides the same tween.
  // fromH names the height the card is showing when the caller has already
  // cleared the slot region that owned it. The ordinary callers omit it and
  // read the live chain; a close release needs the pre-clear value because
  // the region goes away in the same turn the claim does.
  function _startHeightTransition(target, gen, fromH) {
    if (gen >= 0 && (gen !== root._transitionGen || !root._transitionActive)) return
    Menu.trace("panel.heightArm", {
      want: Math.round(target * 10) / 10, gen: gen,
      cur: Math.round(root._currentListH() * 10) / 10,
      claim: Math.round(root._claimListH * 10) / 10,
      searching: root.searching
    })
    const next = Range.clamp(target, 0, root.screenMaxListH)
    const current = Math.max(0, fromH !== undefined ? fromH : root._currentListH())
    // A fit landing inside a page transition is provisional while the
    // transition's install cascade composes (root publish, guard verdicts
    // resolving, target publish): tweening to each intermediate target is
    // the resize-per-publish artifact. Record the target and keep showing
    // the held height; _finishPageTransition tweens once, from the held
    // height to the final target. (Width snaps through the same cascade
    // in _syncWidth for the same reason.)
    if (gen >= 0 && root._transitionActive && gen === root._transitionGen) {
      root._heightTargetH = next
      root._heightAnimGen = gen
      Qt.callLater(() => root._finishPageTransition(gen))
      return
    }
    // The show gate, honoured here for the first time. The width Behavior
    // below already gates on `shown`, and the comment on the no-Behavior
    // block states the rule for both axes: before the opening layout
    // settles, a real size change must not animate. The summoned row set is
    // installed a turn or two after the card is already up, so the fit that
    // follows a summon measures the page being left, and a tween here would
    // carry the card from its height to the summoned one - a 176ms resize of
    // the whole card across the open fade, the exact artifact the gate exists
    // to prevent. Snapping hands the open fade a card that is already its own
    // size.
    //
    // `searching` and `_navInGate` are the gate's escapes: a keystroke or a
    // submenu pick landing inside the window is a real user resize,
    // not the opening layout, and tweening it is what the card has always
    // done for search.
    const gateShut = !root.shown && !root.searching && !root.scopedSearching
      && !root._navInGate
    // A live slot claim owns the card's size through _slotRegionH, animated
    // at the slot's own pace. A fit tween to the RESTING size takes precedence
    // in layoutListH for its whole duration (it prefers _animatedListH over
    // the region) and shrinks the card under an expanded dropdown. While the
    // region owns the size, commit the resting fit without tweening.
    const slotOwns = root._claimListH > 0 || root._slotRegionH > 0
    if (!MotionPolicy.enabled || gateShut || slotOwns || current <= 0 || next <= 0
      || Math.abs(next - current) < 0.5) {
      root._heightAnimating = false
      root._heightAnimGen = gen
      heightTween.stop()
      root._heightTargetH = next
      root._animatedListH = next
      root._committedListH = next
      if (gen >= 0) Qt.callLater(() => root._finishPageTransition(gen))
      return
    }
    root._heightAnimating = false
    heightTween.stop()
    root._heightAnimating = true
    root._heightTargetH = next
    root._heightAnimGen = gen
    root._animatedListH = current
    heightAnim.from = current
    heightAnim.to = next
    heightAnim.restart()
  }

  function finishHeightTransition() {
    if (heightAnim.running) return
    // The fit tween owned the card for a short-dropdown restore. With it
    // landed, the normal region chain can own the size again.
    root.panel._modeRestoreFitOwned = false
    Menu.trace("panel.heightDone", {
      target: Math.round(root._heightTargetH * 10) / 10,
      claim: Math.round(root._claimListH * 10) / 10,
      gen: root._heightAnimGen
    })
    const gen = root._heightAnimGen
    const target = root._heightTargetH
    // A stale generation means a newer transition already owns the card,
    // and a pending fit means a newer size is on its way. Either way the
    // tween is done: drop the animating flag so the region binding reads
    // the live size again instead of parking on a dead target.
    if (gen >= 0 && (gen !== root._transitionGen || !root._transitionActive)) {
      root._heightAnimating = false
      return
    }
    if (gen >= 0 && root._fitPending) {
      root._heightAnimating = false
      return
    }
    if (target < 0) {
      root._heightAnimating = false
      return
    }
    root._heightAnimating = false
    root._animatedListH = target
    // The fit that just landed owns the resting size. Re-deriving from the
    // model here can read a filter's old latch and collapse the card even
    // though the tween delivered the restored page's height.
    root._committedListH = root._handoffReveal && target > 0
      ? target : root._modelListH()
    root.panel._handoffReveal = false
    if (gen >= 0) Qt.callLater(() => root._finishPageTransition(gen))
  }

  // The region size the model implies, with no fit latch in the path.
  // Every other sizing branch lives in listRegionH; this one exists
  // because the recovery path runs right after clearing that latch, and
  // reading the region back there hands over the height the fit was
  // supposed to replace.
  function _modelListH() {
    if (root.gridMode) {
      if (root.rowsModel.length === 0)
        return Math.min(Ui.emptyMinH, root.cappedAvailH)
      // The fit's own answer must be the row set's size, not listRegionH's
      // on-screen hold: a pending fit reads this to learn where to GLIDE to.
      return Math.min(panel._gridContentH(), panel.snappedListH(root.availListH))
    }
    if (root.rowsModel.length === 0)
      return Math.min(Ui.emptyMinH, root.cappedAvailH)
    // The resting fit, never an open slot's growth. This value is latched
    // into exactListH, and the growth is applied on top of the region by
    // growForSlot rather than folded into it - so a slot that opened while
    // a page transition was mid-fit cannot leave the latch holding a
    // dropdown's height after the dropdown closed.
    return Range.clamp(
      panel.snappedListH(root.cappedAvailH), 0, root.screenMaxListH)
  }

  function _resolveFit(fit, fitGen, transitionGen) {
    if (fitGen !== root._fitGen || root._resultReveal) return
    if (root._transitionActive && transitionGen !== root._transitionGen) return
    if (root._transitionActive && !Menu.open) return
    const measured = fit >= 0
    // A fit that could not be measured sizes the card from the model.
    // Routing the failure through listRegionH instead re-derives it from
    // the committed height, which is the value the fit was replacing: the
    // card then keeps its old size until some unrelated event queues
    // another fit, and a page that gained or lost conditional rows never
    // changes size at all.
    const target = measured
      ? Math.min(fit, root.screenMaxListH)
      : root._modelListH()
    if (root._restoreSlotStartH >= 0 && !root._transitionActive) {
      root._committedListH = target
      root._latchedListH = measured ? fit : -1
      return
    }
    // Navigation and content-driven resizes share the one tween; a page
    // transition takes the gen so its slide waits for the height, and a
    // plain resize passes -1 because it has no slide to finish.
    //
    // The tween is armed BEFORE the latch is published below. Writing
    // _latchedListH invalidates listRegionH synchronously and the card
    // height binding reads that region on the same tick, so a tween
    // started after the write would find the card already at its new size
    // and pull it back to the old one before gliding forward.
    root._startHeightTransition(target,
      root._transitionActive && transitionGen === root._transitionGen
        ? transitionGen : -1,
      root._fitFromH >= 0 ? root._fitFromH : undefined)
    root._fitFromH = -1
    if (!measured || (fit === 0 && root.rowsModel.length > 0))
      root._latchedListH = -1
    else root._latchedListH = fit
  }

  // --- card height tween ---

  // One card height tween. Written only by _startHeightTransition and stopped
  // by the invalidation/snap paths; the row's own unfold drives the region
  // directly and never starts this animation.
  NumberAnimation {
    id: heightTween

    target: root.panel
    property: "_animatedListH"
    duration: Ui.resizeMs
    // A short-dropdown mode restore grows the whole card on this tween,
    // so it starts from rest instead of OutCubic's steep first frame.
    easing.type: root._modeRestoreFitOwned
      ? Easing.InOutCubic : Easing.OutCubic
    onFinished: root.finishHeightTransition()
  }

  readonly property NumberAnimation heightAnim: heightTween
}
