pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import qs.features.menu
import Vibranium.Common.Ui 1.0

// Two-phase result handoff and mode fade for the menu card, split from
// MenuPanel along the presentation-timeline boundary. This object owns the
// one handoff value, the view-fade value, the group-result reveal progress
// and the four NumberAnimations that read them; MenuPanel aliases every
// property and forwards the function names, so the filter bar, view tree,
// height flow, frame trace, row install and keyboard routing keep the same
// single state store.
//
// Invariant: every presentation (pageHost opacity, query text opacity,
// filter border/ghost, card fit) is derived from one live progress value.
// No second tween runs on a parallel clock, and a superseded handoff is
// retired by finishResultFade on its completion edge.
Item {
  id: root

  required property var panel
  required property var focusCtrl

  // Animation handles exposed to MenuPanel for forwarders and to the
  // activation sibling for the phase-two restart.
  readonly property alias handoffOutAnim: handoffOut
  readonly property alias handoffInAnim: handoffIn
  readonly property alias viewFadeOut: fadeOut
  readonly property alias viewFadeIn: fadeIn

  function resetViewFade() {
    fadeOut.stop()
    fadeIn.stop()
    root._viewFadeAction = null
    root.viewFade = 1
  }

  // A result selection is a two-phase handoff. ONE value drives it: 0 is
  // the search results in focus, 0.5 is the page-switch edge, 1 is the
  // target page revealed. Four presentations read this value; none of them
  // owns a clock of its own. The two phases keep the first edge for the page
  // switch (commitResultFade runs in the first animation's onFinished), but
  // every derived presentation is computed: a function of the one live value.
  //
  // Start just above zero so the guards that read `handoffActive` are true
  // on the very first frame, before the animation has advanced.
  property real handoff: 0
  readonly property bool handoffActive: root.handoff > 0
  // A filtered result reveals a restored page with a fit; that fit's target
  // is the committed resting size, not the filter's old one-row latch.
  property bool _handoffReveal: false
  // Phase progress in [0,1]; both are pure normalisations of the one value.
  readonly property real handoffOutK: Math.min(root.handoff * 2, 1)
  readonly property real handoffInK: Math.max(0, (root.handoff - 0.5) * 2)
  // The old phase-one Linear 1->0 and phase-two OutCubic 0.3->1 shapes,
  // expressed as functions of handoff. There is no pageHost tween left.
  readonly property real handoffPageOpacity: root.handoff <= 0.5
    ? 1 - root.handoffOutK
    : 0.3 + 0.7 * (1 - Math.pow(1 - root.handoffInK, 3))
  // Query text is the eased complement: the old 1->0 OutCubic textFadeAnim.
  readonly property real handoffTextOpacity: Math.pow(1 - root.handoffOutK, 3)
  // Non-handoff page motion (submenu slide, open seat) keeps its own value;
  // the handoff presentation overlays it without either writing the other.
  property real _pageSlideOpacity: 1

  property var _resultPending: null

  function beginResultFade(it) {
    if (root.handoffActive) root.finishResultFade()
    if (!MotionPolicy.enabled) return
    root._resultPending = it
    // Cycle breaker: the deferred text clear, focus reassert and slide guard
    // all read this value on the start edge; a pure edge cannot start its own
    // clock, so the first frame is written here before they run.
    root.handoff = 0.0001
    root.focusCtrl.grabList()
    handoffOut.restart()
  }

  // Phase two: the query still names this hit, so commit the landing while
  // pageHost is hidden and let the new rows fade in.
  function commitResultFade() {
    const it = root._resultPending
    root._resultPending = null
    if (!root.handoffActive) return
    // The first edge is here: the page switches only when phase one finishes.
    // The non-handoff fallback is already the revealed value, so the frame
    // where handoff reaches 1 cannot fall back to a hidden page.
    root._pageSlideOpacity = 1
    if (!Menu.open || (Menu.query === "" && !(it && it.scopedResult))) {
      root.finishResultFade()
      return
    }
    panel.applyResult(it)
  }

  function finishResultFade() {
    if (root.handoff <= 0) return
    handoffOut.stop()
    handoffIn.stop()
    root._resultPending = null
    // The revealed end state is handoff 1. On this edge the driver returns
    // to its idle origin so ordinary submenu slides own pageHost again;
    // handing the fallback the revealed value keeps that swap seamless.
    root.handoff = 0
    root._pageSlideOpacity = 1
    // The group branch releases the index-follow hold on its expansion
    // edge; clearing it here would let the row-set echo follow the still
    // collapsed group to the viewport top.
    // A close or a superseded selection is retired here too: leaving a
    // partial value behind would hold the handoff guards shut forever.
  }

  NumberAnimation {
    id: handoffOut
    target: root.panel
    property: "handoff"
    from: 0.0001
    to: 0.5
    // Linear over a full clock: OutCubic spent most of its duration already
    // at zero, which read as a few still frames before the page switched.
    duration: Ui.fastMs
    easing.type: Easing.Linear
    onFinished: root.commitResultFade()
  }

  NumberAnimation {
    id: handoffIn
    target: root.panel
    property: "handoff"
    from: 0.5
    to: 1
    duration: Ui.fastMs
    easing.type: Easing.Linear
    onFinished: root.finishResultFade()
  }

  // Entering or leaving search/filter mode is the same kind of handoff as a
  // result landing, with the row-set swap at the hidden midpoint instead of a
  // page jump. ONE value drives it; the page view, the query text, the ghost
  // and the field's accent border are functions of that value, so none of
  // them can fade on a clock of its own or land a frame apart.
  property real viewFade: 1
  property var _viewFadeAction: null

  function _startModeFadeIn() {
    fadeIn.restart()
  }

  function fadeModeChange(action) {
    if (!MotionPolicy.enabled) {
      action()
      return
    }
    // A mode edge already in flight owns the clock. Replacing its action
    // without restarting keeps fast typing from holding the view hidden.
    if (root._viewFadeAction !== null) {
      root._viewFadeAction = action
      return
    }
    root._viewFadeAction = action
    fadeOut.from = root.viewFade
    fadeOut.restart()
  }

  // The curve is the result handoff's: a full shared clock down to zero,
  // then a reveal that starts at 0.3 so the first frame is never an empty
  // card. A mode swap and a result landing read as the same motion.
  NumberAnimation {
    id: fadeOut
    target: root.panel
    property: "viewFade"
    to: 0
    duration: Math.max(1, Math.floor(Ui.fastMs / 2))
    easing.type: Easing.Linear
    onFinished: {
      const action = root._viewFadeAction
      root._viewFadeAction = null
      if (action) action()
      root._startModeFadeIn()
    }
  }

  NumberAnimation {
    id: fadeIn
    target: root.panel
    property: "viewFade"
    from: 0.3
    to: 1
    duration: Math.max(1, Math.ceil(Ui.fastMs / 2))
    easing.type: Easing.OutCubic
  }

  function consumePendingResult() {
    const it = panel.pendingResult
    panel.pendingResult = null
    if (!it || !Menu.open || it.pageId === undefined) return
    if (!Menu.hasPage(it.pageId)) return
    root.beginResultFade(it)
    if (root.handoffActive) return
    panel.applyResult(it)
  }

  // Shared by global and scoped group results. Hold the outgoing size
  // through the swap, then blend toward the revealed row. Once the blend
  // completes, the row alone drives both unfold and fold down to rest.
  property var _resultReveal: null
  property real _resultRevealProgress: 0
  readonly property bool _resultRevealReady: {
    const reveal = root._resultReveal
    return !reveal || (!!reveal.row && root._resultRevealProgress >= 1
      && Math.abs(reveal.row.height - reveal.row.settledHeight) < 0.5)
  }

  NumberAnimation {
    id: resultRevealAnim
    target: root.panel
    property: "_resultRevealProgress"
    from: 0
    to: 1
    duration: Ui.resizeMs
    easing.type: Easing.OutCubic
  }

  function _clearResultReveal() {
    if (!root._resultReveal) return
    resultRevealAnim.stop()
    root._resultReveal = null
  }

  function _attachResultReveal(reveal, row) {
    const restH = panel._modelListH()
    panel._committedListH = restH
    panel._latchedListH = -1
    panel._restoreSlotStartH = -1
    panel._fitFromH = -1
    panel._fitPending = false
    panel._fitGen++
    root._resultReveal = { fromH: reveal.fromH, restH: restH, row: row }
    if (panel._transitionActive) panel._finishPageTransition(panel._transitionGen)
    if (MotionPolicy.enabled) resultRevealAnim.restart()
    else root._resultRevealProgress = 1
  }

}
