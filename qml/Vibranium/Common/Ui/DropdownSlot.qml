pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Vibranium.Common.Ui 1.0
import "../Core/math/Range.js" as Range

// Standard in-flow dropdown slot shared by every surface that unfolds
// content under a row: the settings menu (ctrl-i description, select
// dropdowns, inline editors, expandable bodies) and the app launcher
// (ctrl-i description, delete confirmation). One motion everywhere - the
// height eases open/closed on the shared Glide curve while the content
// fades in/out - so a dropdown reads the same on every surface.
//
// CONTENT: inline content is a single child that fills the slot's width
// and reports its own height through the host. Columns size themselves
// like any row chrome; a Loader child keeps the deferred pattern
// (Menu.Entry's expandSlot) and can use `closing` to stay alive through
// the close animation, or wait for closeFinished to release on the
// terminal edge.
//
// NESTED CONTENT: `nestedContent` is the same deferral, owned here so a
// consumer with an expensive body does not hand-roll the gate per
// dropdown. The slot constructs the component when it opens, keeps the
// instance through the close animation and releases it on the same
// terminal edge closeFinished marks, so a closed slot owns no controls at
// all: a per-row delegate that would build a field and a button row for
// every row in a list builds them for the one row that is open. The gate
// is `open || closing`, the same rule the hand-written Loader follows, so
// an open slot's geometry, motion and item lifetime are unchanged.
// `nestedItem` is the live instance (null while released) for a consumer
// that drives the body imperatively - focus, reveal, reset - instead of
// holding an id into a tree that may not exist; watch it, or the body's
// own Component.onCompleted, for a body constructed after the state that
// needs it flipped.
//
// The body is created into the content host, not into a Loader: a Loader
// takes over the size of the item it loads, which would silently widen an
// inset body (a Column at `width: parent.width - 2 * Ui.m`) to the full
// slot width. Parented to the host instead, a gated body sizes itself
// exactly like an inline one and is the host's last child.
//
// GEOMETRY: the height is a pure linear sum of topGap plus content height
// plus `gap`, so a parent's height tracks each slot's animation 1:1 - the
// close lands exactly when the slot does, no end-of-animation pop. Stacked
// slots anchor at 0 under the previous slot's bottom and leave topGap at 0,
// since the slot above already ends in its own gap; standalone slots
// unfolding straight under a row line set topGap to Ui.m and anchor at 0,
// so the padding above rides the same tween as the content below.
//
// MOTION: `MotionPolicy.enabled` decides whether a slot eases at all, here
// and for every surface, because the one other thing that can suppress the
// tween - a host landing the slot for an unfold that resizes its region -
// is a per-call-site verdict, not a rule. A dropdown whose region does not
// have to grow (there is room for it, or the rows below slide down to
// reveal it) was never landed, so it eased on while its twin in a shorter
// window snapped: the same control animated or did not depending on the
// size of the screen it was opened on. Whether the shell moves is the
// user's setting; where the room is, is the host's business.
Item {
  id: root

  // Drives both the height and the fade.
  property bool open: false
  // A restore unfolds a slot whose live height the card follows frame by
  // frame. OutCubic spends its first frames steeply, which lands a tall
  // dropdown a quarter of the way in one frame and reads as a jump; the
  // symmetric curve starts at rest so the card's growth is continuous.
  property bool softOpen: false
  // Breathing room below the content while open.
  property real gap: Ui.m
  // Breathing room above the content while open, owned here rather than by
  // the consumer's anchor margin so the row sums one animated height instead
  // of a height plus a snapping margin. Standalone slots unfolding straight
  // under a row line set Ui.m; slots stacked under another slot leave 0,
  // since the slot above already ends in its own gap. Anchors stay at 0 -
  // the padding rides inside the height tween, so open and close glide as
  // one motion with no end-of-animation pop.
  property real topGap: 0

  // Suppress this slot's motion and put it where it is going, now. A host
  // sets it when the slot's unfold is about to resize the region it lives
  // in: the region has already reached its destination, so a slot still
  // easing into it reads as a second, unrelated motion arriving after the
  // intended motion.
  //
  // LATCHED for the whole open AND close, because the region stops growing
  // the moment the slot starts closing - a collapse decided by a flag that
  // has already fallen would ease while the region it belongs to is already
  // back at rest, which is the same seam in the other direction. The host
  // owns both edges: it raises this for an unfold and clears it before the
  // next one, because only it knows whether that next unfold resizes the
  // region too. `land` is what actually applies it; assigning the flag
  // alone would not, see below.
  property bool settle: false

  // True while a just-closed slot is still animating away. Consumers
  // with deferred content (Loaders) keep it alive until the close
  // animation finishes, then unload.
  readonly property bool closing: root._closing

  // The close reached its end: `closing` is false again and the whole fade
  // is over, so a consumer holding deferred content may release it here
  // instead of watching `closing`. Emitted once per close that runs to the
  // end, on the terminal edge (both tweens landed, see the close machinery
  // below); a reopen before that edge cancels the pending emission. The
  // fallback timer is parented to the slot, so a destroyed slot takes it
  // down with it.
  signal closeFinished

  // Deferred body. Assign the content as a Component instead of declaring
  // it inline: the slot builds it on open, keeps it through the close fade
  // and releases it when the grace window ends, so a closed slot owns no
  // controls. Inline content (the default property) is still the cheap form
  // and keeps working unchanged.
  property Component nestedContent: null

  // The live body, null while the slot holds none. `var`, not Item: the
  // Component is the consumer's, and the slot does not know (nor need to
  // know) which type comes out of it.
  readonly property var nestedItem: root._nested

  // The body instance the gate holds, private; `nestedItem` is the public
  // view of it. Starts empty, so a slot never has a body before its first
  // open, whatever the consumer bound `open` to.
  property var _nested: null

  // Create, release, or do nothing. The verdict is read here rather than
  // cached in a derived property: this runs from the change handlers of
  // `open` and `closing`, and a binding on those re-evaluates inside the
  // notification, where it still reports the previous value.
  function _syncNested() {
    const wanted = root.nestedContent !== null && (root.open || root.closing)
    if (wanted) {
      if (root._nested === null) {
        root._nested = root.nestedContent.createObject(contentHost)
        // The deferral this primitive exists for: a closed slot owns no
        // controls at all, so a per-row delegate builds its body for the one
        // row that is open rather than for every row in the list.
      }
    } else if (root._nested !== null) {
      root._nested.destroy()
      root._nested = null
    }
  }

  height: root.open ? root.topGap + contentHost.height + root.gap : 0
  clip: true
  opacity: root.open ? 1 : 0

  // The dropdown's BODY background. The slot owns it, so every surface that
  // unfolds through this primitive gets the same fill behind its content: a
  // host never has to remember to draw a separate rectangle, and the fill is
  // present no matter which path opened the slot (a key, a click, a deep
  // search landing or a filtered child). It follows `open || closing` and the
  // slot's own height, so the reveal and the fold animate with the body.
  // The cursor bars (List's selection bar, a group's focusBar, an option cell)
  // sit on top of this and remain the focus indicator.
  property bool background: false
  property color backgroundColor: Ui.tint("background_1", 0.45)

  Rectangle {
    id: slotBackground
    parent: root
    z: -1
    anchors.fill: parent
    visible: root.background && (root.open || root.closing)
    color: root.backgroundColor
    radius: RoundingPolicy.radius
    // No border: the dropdown already carries its own hairline (the divider at
    // the slot head), and a second one on the fill reads as a doubled line
    // under the subtext at the row/dropdown joint.
    border.width: 0
  }

  // The height this slot is heading for, readable the instant it opens:
  // contentHost has already measured the content, and the Behavior below
  // is only the journey from 0 to this. Consumers that must place
  // something against a row mid-unfold (the list's reveal, see
  // List.rowSettledHeight) need the destination, not the current frame.
  readonly property real settledH: root.open ? root.topGap + contentHost.height + root.gap : 0
  // The destination held through the close. settledH drops to zero the
  // instant `open` flips, so a consumer measuring its fade or progress
  // against the live value would jump to the end of the curve mid-fold.
  // Cleared when the close releases (see _releaseClose): held past it, the
  // latch would be the denominator of the next unfold's fade progress
  // (Entry.expandFade divides by it) while the new content has not been
  // measured yet - a stale height from the previous fold standing in for
  // this one's destination.
  property real _settledHLatch: 0
  onSettledHChanged: if (settledH > 0) _settledHLatch = settledH
  // Public read of the latch above, for consumers that divide by the held
  // destination (Entry.expandFade) without naming the private state.
  readonly property real latchedH: root._settledHLatch

  // Unfold pacing: constant velocity (Ui.slotVpx) between the shared
  // duration floor and cap, derived from the unfolded height - top gap,
  // content and gap alike - never a hardcoded per-slot number. Close uses
  // the same pacing off the same height, so both directions match. The
  // close release below waits for BOTH tweens' terminal values (this one
  // and the fade), so deferred content never unloads mid-close on a slot
  // of any height; the fallback timer's interval is still the longer of
  // the two, for the no-edge path documented there.
  readonly property int slotMs: Range.clamp(
    Math.round((root.topGap + contentHost.height + root.gap) / Ui.slotVpx * 1000),
    Ui.fastMs, Ui.slowMs)

  // True while the slot is being held at its destination because its unfold
  // resizes the region. Not a binding: `settle` is raised imperatively by the
  // host (see the note on it), and a binding here would be read once and
  // then re-evaluated at a moment the Behavior has already passed.
  property bool _held: false
  // Public read of the hold above, for hosts tracing or gating on it.
  readonly property bool held: root._held

  // Put the slot at its destination and keep it there for the rest of this
  // unfold.
  //
  // The flag goes up FIRST and synchronously; the value is written on the next
  // turn. Both halves are load-bearing and for different reasons.
  //
  // The flag, synchronously: QQuickBehavior::write reads its own `enabled`
  // when the property is written and takes a bypass branch straight to the
  // value when that is false. It reads the plain member, not a re-evaluated
  // binding, so a host that raised this from a change handler would always
  // lose the race - the slot's height is written during the same propagation
  // that publishes the verdict, and the Behavior has already armed by the
  // time any binding chain re-runs. There is no stop to call instead: the
  // declared Glide is a template Qt clones per trigger (see the note on both
  // Behaviors) and QQuickBehavior itself has none.
  //
  // The value, deferred: writing `height` here would be a write INTO the
  // evaluation that produced the verdict. The row's settled height is the
  // claim (List.revealNeedH), the claim is what calls this, and the write
  // would travel straight back up it - a loop through
  // height -> revealNeedH -> MenuPanel._latchClaim, which Qt answers by
  // dropping the value. `callLater` puts the write in the next event-loop
  // turn, still before the next frame is rendered, so the tween is disabled
  // in time and the slot is never seen part-way open. This is the cycle
  // breaker: the one imperative latch that stops that binding loop.
  //
  // The epoch is the second half of the contract. `callLater` is a promise
  // about the NEXT turn, not about which hold is still current when it runs;
  // land followed by release before the turn leaves a queued write that
  // would otherwise pin a released slot to a target from a fold that is over.
  property int _landEpoch: 0

  function land() {
    if (root._held) return
    root._held = true
    root.settle = true
    const epoch = ++root._landEpoch
    Qt.callLater(function() { root._writeLanded(epoch) })
  }

  // Landing swaps to equivalent Binding objects instead of assigning the
  // properties: an assignment would destroy the live bindings and pin the
  // slot at its largest height, so nested content that later collapses would
  // leave the difference as blank space. The Binding writes the same value
  // through to the destination with the Behavior disabled, then keeps
  // tracking contentHost.height for the rest of the unfold.
  property bool _landedHold: false

  function _writeLanded(epoch) {
    // A second land cannot land a stale target: the epoch must still be the
    // one this write was queued for, and the hold it belongs to must still be
    // live. Without both checks a deferred write from a released hold sets
    // _landedHold while _held is false, so the landed Binding and the
    // re-armed Behavior become two writers on height.
    if (epoch !== root._landEpoch || !root._held) return
    root._landedHold = true
  }

  // Release the hold, so the NEXT unfold on this slot can ease. The host
  // calls it when the current unfold is over - `_held` is the gate both
  // Behaviors read, so leaving it set would freeze the slot for good rather
  // than for the one dropdown. Bumping the epoch retires any deferred write
  // the hold queued but that has not run yet.
  function release() {
    root._landEpoch++
    root._held = false
    root.settle = false
    root._landedHold = false
  }

  Binding {
    target: root
    property: "height"
    when: root._landedHold
    value: root.open ? root.topGap + contentHost.height + root.gap : 0
  }
  Binding {
    target: root
    property: "opacity"
    when: root._landedHold
    value: root.open ? 1 : 0
  }

  // Whether this slot eases. The policy alone decides, narrowed by the hold:
  // a slot a host has landed is not a slot with a slower tween, it is a slot
  // already where it is going. The two Behaviors below are the only readers,
  // and both are gated rather than shortened, so with the switch off the value
  // is written straight to the target - the same landing, minus the motion.
  // A slot that hosts nested rows follows their live geometry instead of
  // easing again: their own slots already animate the same height, and a
  // second ease restarts at each child step with a shifting endpoint.
  property bool followNested: false
  // Read through the slot's OWN `open`, not the bare flag. Following a nested
  // body is a verdict about an OPEN slot - once the slot is closing, THIS
  // slot's fold is the motion. `open` is also the first term the height
  // binding below reads, so by the time a close writes the height the gate
  // has the same answer the write did; a verdict read from the host can be a
  // propagation late and leave the Behavior disabled for exactly the write
  // that starts the fold. Measured with the bare flag: the row snapped
  // 329->47 in one frame and the close seat, reading that as a finished fold,
  // restored the whole scroll in a single write.
  // A host's follow verdict describes the slot AFTER its own unfold, never
  // during it. A nested body live on the first frame otherwise disables the
  // Behavior at the height write and the slot snaps to full size before its
  // content builds. Latched imperatively: a derived comparison can flip in
  // the same tick as the write and lose that race.
  property bool _unfoldDone: false
  onHeightChanged: {
    if (root.open && root.settledH > 0
      && root.height >= root.settledH - 0.5) root._unfoldDone = true
    // The fold's height landing is one half of the close's terminal edge;
    // the check itself lives with the close machinery below.
    root._checkCloseTerminal(root._closeGen)
  }

  // The fade landing is the other half. Observed live, not inferred from
  // the height landing: the two tweens run different clocks (slotMs
  // against Ui.normalMs), so either can land last.
  onOpacityChanged: root._checkCloseTerminal(root._closeGen)

  readonly property bool motion: MotionPolicy.enabled && !root._held
    && !(root.followNested && root.open && root._unfoldDone)

  Behavior on height {
    enabled: root.motion
    Glide {
      ms: root.slotMs
      // OutCubic starts fast; on a tall body that first step reads as a
      // stutter. The fold is always gentle, and a restore open is too when
      // its height drives the card resize.
      easing.type: root.closing || root.softOpen
        ? Easing.InOutCubic : Easing.OutCubic
    }
  }

  Behavior on opacity {
    enabled: root.motion
    Glide { ms: Ui.normalMs; easing.type: Easing.OutCubic }
  }

  // The unfold, per frame. Both the height and the fade are driven by
  // animation clones that carry no signal, so the frame loop on the slot is
  // the only place the curve is legible - and the two do not land together,
  // which is why the close release below waits for both terminal values
  // rather than either one.

  default property alias content: contentHost.data

  // Width is anchor-driven so `width: parent.width` bindings inside the
  // content keep resolving to the slot's width; height mirrors whatever
  // the content reports, offset by topGap so the padding above rides the
  // same tween as the content below. A gated body lands here too, so it
  // measures itself against the same width an inline one does.
  Item {
    id: contentHost

    anchors.left: parent.left
    anchors.right: parent.right
    y: root.topGap
    height: contentHost.childrenRect.height
  }

  property bool _closing: false

  // --- the close release: a terminal-value edge, not a window -----------
  //
  // The fold is TWO tweens. Height runs slotMs, opacity runs Ui.normalMs,
  // and slotMs is floored at Ui.fastMs, so a short slot fades out longer
  // than its height lands and a tall slot folds longer than it fades.
  // Releasing on either value reaching its target would tear deferred
  // content out of a still-visible fold, so the release waits for BOTH:
  // height at its destination (0, within half a pixel, the PowerMenu
  // settle tolerance) and opacity at its destination (0), observed live
  // on their change edges. Which tween lands last is the slot's own
  // geometry deciding, not a duration being guessed at.
  //
  // The one turn of `callLater` after that observation is coalescing, not
  // readiness: the terminal values are already on screen when it is
  // queued. It exists because the release must land AFTER the list has
  // reconciled the height-zero layout. The consumer's close restore
  // (MenuPanel._closeSeatDone) snaps the scroll to the pre-open origin
  // when `closing` clears, but the list applies a resized delegate to its
  // content height on its own schedule - a frame after the slot's height
  // hits zero - and reconciles against that. Clearing `closing` in the
  // height edge's own turn puts the restore snap BEFORE the reconcile, so
  // the reconcile wins and leaves the scroll one row short. One deferred
  // turn puts the release strictly after that pass, so the restore is the
  // last writer. No fold value exposes the reconcile itself as an edge in
  // this component; the coalesce only has to outlive the turn that
  // publishes it, which is what `callLater` is for.
  //
  // Generation-guarded: `_closeGen` bumps on every arm and every release,
  // so a deferred release from a superseded close (a reopen landed first)
  // is a no-op, and the terminal edge emits exactly once.
  property int _closeGen: 0

  function _closeTerminalReached(): bool {
    return !root.open && Math.abs(root.height) < 0.5 && root.opacity <= 0.001
  }

  function _checkCloseTerminal(gen) {
    if (gen !== root._closeGen || !root._closing || root.open) return
    if (!_closeTerminalReached()) return
    Qt.callLater(() => root._releaseClose(gen))
  }

  function _releaseClose(gen) {
    if (gen !== root._closeGen || !root._closing || root.open) return
    root._closeGen++
    root.closeGrace.stop()
    root._settledHLatch = 0
    root._closing = false
    root.closeFinished()
  }

  // Bounded fallback for the one path with no terminal edge: a motion-
  // policy flip mid-fold stands the Behaviors down with the property
  // frozen part-way, so no change edge ever delivers the destination.
  // The interval is the longer tween plus a frame - the bound by which
  // the fold itself must be over - and the normal release above stops
  // the timer, so it fires only when the edge never came. Owner: this
  // slot. Set: on close. Cleared: on release or reopen.
  // A property, not a child - the default property routes children into the
  // content host.
  property Timer closeGrace: Timer {
    interval: Math.max(root.slotMs, Ui.normalMs) + 20

    onTriggered: root._releaseClose(root._closeGen)
  }

  onOpenChanged: {
    if (root.open) {
      root._closeGen++
      root._unfoldDone = false
      root._closing = false
      root.closeGrace.stop()
    } else {
      root._closing = true
      const gen = ++root._closeGen
      root.closeGrace.restart()
      // Arm-time check: with motion off (or a landed hold) the snap writes
      // the terminal values in this same turn - possibly before this
      // handler runs - so an already-landed fold releases here rather
      // than waiting for a change edge that has already fired.
      root._checkCloseTerminal(gen)
    }
    root._syncNested()
  }

  // The terminal edge: `closing` clearing is the release point. It also
  // clears on a reopen before that edge, where `open` is true again
  // and the body simply stays.
  onClosingChanged: {

    root._syncNested()
  }

  // A content swap is a release plus a create - the held body belongs to
  // the component that is no longer assigned, and `_syncNested` only
  // creates when the slot holds nothing.
  onNestedContentChanged: {
    if (root._nested !== null) {
      root._nested.destroy()
      root._nested = null
    }
    root._syncNested()
  }

}
