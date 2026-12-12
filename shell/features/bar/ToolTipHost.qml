pragma ComponentBehavior: Bound
// qmllint disable uncreatable-type
import QtQuick
import Quickshell
import Quickshell.Wayland
import qs.common
import "../../common/ui/ToolTip.js" as Place
import "../../common/ui/AnchorMap.js" as AnchorMap

// The bar's tooltip host: one shared surface per BarView (per screen).
//
// The bar's own window is the strip, so a bubble cannot live inside it - a
// hint under a 30px module would be clipped by the surface it is drawn on.
// This host maps the shell's passive `vibranium:hud` layer on the served
// bar's screen and parks the shared ToolTip there. The bubble's content,
// chrome, fade, snapshot and sizing are all common/ui/ToolTip; this file owns
// only the surface, the winner election and the screen-space placement.
//
// Requests: declarative ToolTipRequest objects push snapshots
// {anchor, window, suppressed, text, lines, markup, maxWidth} on every
// relevant change; the tray's controls use the same declarative path.
// Highest activation serial wins. Hidden always pays the hover delay; a
// winner change while shown swaps instantly with no re-delay. A suppressed
// snapshot cancels a pending reveal outright and hides a shown bubble;
// clearing suppression re-arms the normal delay.
//
// The surface is a transparent full-screen overlay with an empty input
// region: it must never take a pointer or a key, and it must not be the thing
// the bar's own hover is computed against.
LayerSurface {
  id: root

  // Where the bar sits: "top" prefers a bubble below it, "bottom" above.
  property string barPosition: "top"
  // Gap between the bar edge and the bubble (the shared spacing token).
  property int gap: Ui.toolTipGap
  // Hover delay: a newly served request shows only after the cursor has
  // rested this long. Shared by all requests; no consumer overrides it.
  property int delay: Ui.toolTipDelay

  // Whether the bubble has been placed since the surface appeared. The surface
  // maps at its default size, so `place()` can only run after the compositor
  // configures it and the anchor maps across windows - one or two frames after
  // the window is on screen. The bubble is opaque only once it has been placed.
  property bool _placed: false
  property bool _show: false
  // Whether the served snapshot is suppressed. The bubble binds the same
  // fact (ToolTip.suppressed owns its fade); this read owns the host's delay,
  // so a suppression cancels a pending reveal and clearing it re-arms the
  // normal delay instead of revealing on the host's already-fired edge.
  readonly property bool _suppressed: root._req ? root._req.suppressed === true : false

  // The served snapshot {bind, rev, anchor, window, suppressed, text, lines,
  // markup, maxWidth}, or null while nothing is served.
  property var _req: null
  // Active snapshots, at most one per bind plus the "tray" token.
  property var _reqs: []
  // The bind token the delay was last armed for. The delay restarts only when
  // the winner changes, never on snapshot updates, or a live text feed
  // (battery, weather) would hold the timer shut while pending.
  property var _winner: null
  // Activation serial; highest rev wins.
  property int _rev: 0

  // One deferred placement per turn. The winner captured when a pass is
  // scheduled retires it if a new winner is elected before it runs, so a late
  // callback cannot park the new snapshot with the old anchor's settle
  // assumptions. Same coalescer shape as IslandHost.requestPark().
  property bool _placeQueued: false

  // Whether the served request has anything to paint. Read against the raw
  // request, not the bubble's snapshot, because a new winner must map the
  // surface before its content has been captured.
  readonly property bool hasRequest: root._req !== null
    && (root._req.text !== ""
      || (root._req.lines !== null && root._req.lines !== undefined
        && root._req.lines.length > 0))

  // Store-or-replace the snapshot for bind (identity match, so no key
  // management), assigning a fresh rev on first activation only.
  function _serve(bind, snap) {
    const next = []
    let seen = false
    for (let i = 0; i < root._reqs.length; i++) {
      const r = root._reqs[i]
      if (r.bind === bind) {
        next.push({
          bind: bind, rev: r.rev, anchor: snap.anchor, window: snap.window,
          suppressed: snap.suppressed === true,
          text: snap.text, lines: snap.lines, markup: snap.markup,
          maxWidth: snap.maxWidth
        })
        seen = true
      } else {
        next.push(r)
      }
    }
    if (!seen) {
      root._rev++
      next.push({
        bind: bind, rev: root._rev, anchor: snap.anchor, window: snap.window,
        suppressed: snap.suppressed === true,
        text: snap.text, lines: snap.lines, markup: snap.markup,
        maxWidth: snap.maxWidth
      })
    }
    root._reqs = next
    root._elect()
  }

  function _retire(bind) {
    root._reqs = root._reqs.filter(r => r.bind !== bind)
    root._elect()
  }

  // Serve the highest-rev snapshot with a usable anchor and window.
  function _elect() {
    let best = null
    for (let i = 0; i < root._reqs.length; i++) {
      const r = root._reqs[i]
      if (!r.anchor || !r.window) continue
      if (!best || r.rev > best.rev) best = r
    }
    const winner = best ? best.bind : null
    const changed = winner !== root._winner
    root._winner = winner
    root._req = best
    if (!best) {
      showTimer.stop()
      root._show = false
      return
    }
    // A suppressed winner arms no delay while it cannot paint; clearing the
    // suppression re-arms it (on_SuppressedChanged below).
    if (best.suppressed === true) {
      showTimer.stop()
      root._show = false
      return
    }
    // Hidden or still delay-pending: a new winner pays the full delay. Shown:
    // swap instantly. Same winner updating: touch nothing.
    if (changed && !root._show) showTimer.restart()
  }

  // The bar hides every hint when the whole strip goes away; targeted
  // retirement belongs to each request's own active edge.
  function hide() {
    root._reqs = []
    root._winner = null
    root._req = null
    showTimer.stop()
    root._show = false
  }

  Timer {
    id: showTimer

    interval: root.delay
    onTriggered: {
      // Revalidate: the winner may have retired (or been suppressed) while
      // waiting.
      if (!root._req) return
      if (root._req.suppressed === true) return
      root._show = true
    }
  }

  // While a slot-reorder drag is live on the served bar window no bubble may
  // spawn: a tooltip popping over a module mid-drag would sit between the
  // cursor and the item it's hovering. Read through a dying window mid-reload
  // yields undefined -> the bool binding warns, so guarded.
  function slotDragActive(): bool {
    try {
      const r = root._req
      const w = r ? r.window : null
      return w ? w.slotDragActive === true : false
    } catch (e) { return false }
  }
  readonly property bool dragModeActive: root.slotDragActive()

  function hostScreen(): var {
    try {
      const r = root._req
      const w = r ? r.window : null
      return w ? w.screen : null
    } catch (e) { return null }
  }

  // Full-screen transparent overlay on the served bar's screen. It stays
  // mapped through the bubble's closing fade, then unmaps with it.
  screen: root.hostScreen()
  visible: (root._show || bubble.visible)
    && (root.hasRequest || bubble.hasContent) && !root.dragModeActive

  // A passive bubble must never eat input: the window is full-screen
  // transparent, so without a mask its default clickable region would be the
  // whole screen. An empty region makes every click pass through.
  mask: Region { width: 0; height: 0 }

  surface: "vibranium:hud"
  WlrLayershell.keyboardFocus: WlrKeyboardFocus.None

  // The shared bubble. It is not placed by ToolTip's own window-relative
  // engine: the bar's anchor lives in another surface, so `place()` below
  // maps it across and writes x/y in screen coordinates.
  ToolTip {
    id: bubble

    autoPlace: false
    placed: root._placed
    // The host already owns the hover delay; the bubble reveals on its edge.
    delay: 0
    maxWidth: root._req ? root._req.maxWidth : Ui.toolTipMaxWidth
    text: root._req ? root._req.text : ""
    lines: root._req ? root._req.lines : []
    markup: root._req ? root._req.markup : false
    suppressed: root._req ? root._req.suppressed === true : false
    open: root._show && root._req !== null
    onWidthChanged: if (root._placed) root.place()
    onHeightChanged: if (root._placed) root.place()
  }

  // Coalesce the geometry-triggered placements to one per event-loop turn and
  // close over the winner that scheduled them. A pass queued for a retiring
  // _req is inert once a new winner is elected; the new winner's own settle
  // hooks schedule its placement. Synchronous callers pass no captured winner
  // and keep reading live state.
  function requestPlace() {
    if (root._placeQueued) return
    root._placeQueued = true
    const winner = root._winner
    // A timer owned by this host cannot fire after teardown; a Qt.callLater
    // callback can, and then reads a destroyed object in an invalid context.
    placeTimer.winner = winner
    placeTimer.start()
  }

  Timer {
    id: placeTimer
    interval: 0
    repeat: false
    property var winner: null
    onTriggered: {
      if (root._placeQueued === false) return
      if (winner !== root._winner) return
      root._placeQueued = false
      root.place(winner)
    }
  }

  // Live anchor tracking, ToolTip._watchPosition's technique adapted to this
  // host's imperative place(): the key encodes the served anchor's and every
  // ancestor's x/y/width/height/scale/rotation/transformOrigin up to the bar
  // content item, so a module move under a shown bubble re-places it with no
  // open, winner or content change. The re-place goes through requestPlace,
  // which captures the current winner and whose timer rechecks it - a pass
  // queued for a retiring winner stays inert, and on_WinnerChanged below
  // retires the coalescer for the next winner's own settle hooks. Gated on
  // _placed like the bubble-size handlers: before the first place the
  // visible/mapping/configure hooks own placement and read live geometry
  // when they run, so a pre-place move is not lost.
  readonly property string _anchorWatch: {
    const r = root._req
    if (r === null || r === undefined || !r.anchor || !r.window) return ""
    try {
      return AnchorMap.watchKey(r.anchor, r.window.contentItem || null)
    } catch (e) { return "" }
  }
  on_AnchorWatchChanged: if (root._placed) root.requestPlace()

  // Park the bubble next to the served module on every appearance, whenever
  // the surface maps/configures, and whenever the bubble's live size changes.
  // The settle is the SCREEN's, not the surface's: a mapping surface is still
  // at its placeholder size, and the screen is known from the bar's window.
  function place(capturedWinner) {
    if (capturedWinner !== undefined && capturedWinner !== root._winner) return
    if (!root._req || !root._req.anchor || !root._req.window) return
    // `screen` is a Quickshell screen info: the runtime object carries the
    // QtQuick Screen members, qmllint's stub does not.
    // qmllint disable missing-property
    const screenW = root.screen ? root.screen.width : root.width
    const screenH = root.screen ? root.screen.height : root.height
    // qmllint enable missing-property
    if (!(screenW > 100) || !(screenH > 100)) return
    const barH = root._req.window.height
    const anchor = root._req.anchor
    const content = root._req.window.contentItem
    // The anchor's parent origin plus its own x/y: its press scale is not a
    // move, and the bar never transforms a module's laid-out box. Null when
    // the anchor can no longer be mapped (destroyed mid-hover); the bubble
    // keeps its last park rather than snapping anywhere on a dead read.
    const mapped = AnchorMap.mappedRect(anchor, content)
    if (mapped === null) return
    // The anchor in screen coordinates: the bar's strip is one rectangle at
    // the screen's top or bottom edge, and the module's x is within it.
    const result = Place.place({
      anchor: {
        x: mapped.x,
        y: root.barPosition === "bottom" ? screenH - barH : 0,
        width: mapped.width,
        height: barH
      },
      bounds: { width: screenW, height: screenH },
      size: { width: bubble.width, height: bubble.height },
      preferred: root.barPosition === "bottom" ? "top" : "bottom",
      align: "center",
      gap: root.gap,
      edge: root.gap
    })
    const x = result.x
    const y = result.y
    bubble.x = Math.round(x)
    bubble.y = Math.round(y)
    root._placed = true
  }

  // A slot-reorder drag cancels a pending or shown bubble instantly; when it
  // ends with the cursor still on the module, restart the hover delay.
  onDragModeActiveChanged: {
    if (root.dragModeActive) {
      showTimer.stop()
      root._show = false
    } else if (root._req) {
      showTimer.restart()
    }
  }
  // Suppression is the same cancel/re-arm edge for the host's own delay as
  // a drag is: stop a pending reveal, hide a shown bubble (its open edge
  // falls with _show, and its suppressed binding drives the fade), then
  // pay the normal delay again when the suppression clears.
  on_SuppressedChanged: {
    if (root._suppressed) {
      showTimer.stop()
      root._show = false
    } else if (root._req) {
      showTimer.restart()
    }
  }
  // A new election starts a fresh placement cycle: retire the coalescer so the
  // new winner's settle hooks can schedule their own deferred pass. The stale
  // callback rechecks the winner and leaves this cycle's latch alone.
  on_WinnerChanged: root._placeQueued = false
  on_ReqChanged: if (root.visible) {
    // The text binds _req and updates in this turn. A winner swap while the
    // bubble is shown must move it now too: deferring place left the new text
    // painted at the outgoing module's x/y for a frame.
    root.place()
    root.requestPlace()
  }
  onVisibleChanged: {
    // Place on the spot as well as after the configure: the first present is
    // built from the bubble's coordinates now, and the deferred-only pass left
    // it unplaced for that frame.
    if (root.visible) {
      root.place()
      root.requestPlace()
    }
    // The next bubble has to be placed on its own screen before it paints:
    // keeping the latch through the hide would show it at the old position.
    else root._placed = false
  }
  onBackingWindowVisibleChanged: if (root.backingWindowVisible) root.requestPlace()
  // `100` is the surface's placeholder size, not a threshold about the bubble:
  // an anchored PanelWindow carries no real geometry until the compositor
  // configures it, so a width at or below it means this is a pre-configure
  // pass. `place` clamps against `root.width` and maps the anchor across into
  // the bar window, and neither answer is real at that size.
  onWidthChanged: if (root.width > 100) root.requestPlace()
}
