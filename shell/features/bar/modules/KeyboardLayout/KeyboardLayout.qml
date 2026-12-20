pragma ComponentBehavior: Bound
import QtQuick
import qs.common
import qs.services
import qs.features.bar
import qs.features.bar.control

import Vibranium.Common.Ui 1.0

// Keyboard layout indicator: the active layout as a lowercased two-letter
// code ("us", "de", "ru"), or as its country flag when
// shell.statusbar.keyboardLayoutFlag is on (default off). Clicking switches
// layouts; the label slidefades in, from the top on next and from the bottom
// on prev. Reads the shared Keyboard singleton (hyprland request socket at
// boot, activelayout and configreloaded events after), so switching layouts
// updates instantly and there is no second socket or process here. With a
// single configured layout the module collapses away.
CollapsibleSlot {
  id: root

  // Prefer the configured XKB layout identifier from the Keyboard service:
  // "Spanish" is configured as "es", not reducible to "sp". The description
  // reduction stays as a fallback for compositors that publish no index.
  function _codeFor(description, authoritative) {
    const code = String(authoritative ?? "").trim()
    if (code !== "") return code
    const l = String(description ?? "").trim()
    if (l === "") return ""
    const m = l.match(/\(([^)]+)\)/)
    return (m ? m[1] : l.slice(0, 2)).toLowerCase()
  }

  readonly property string code: root._codeFor(Keyboard.layout, Keyboard.layoutCode)

  // A pair of Unicode regional indicators renders as one country flag in a
  // color emoji font (Noto Color Emoji). Country layouts have a two-letter
  // code; longer or non-country codes ("epo", "latam") have no flag and stay
  // as text.
  function _flagFor(code) {
    const m = String(code ?? "").match(/^([a-z]{2})(?![a-z])/)
    if (!m) return ""
    const cc = m[1]
    return String.fromCodePoint(
      0x1f1e6 + cc.charCodeAt(0) - 97,
      0x1f1e6 + cc.charCodeAt(1) - 97
    )
  }

  readonly property string flag: root._flagFor(root.code)
  readonly property bool showFlag: Settings.value("shell.statusbar.keyboardLayoutFlag") === true

  // The displayed value is written explicitly rather than bound: the flip
  // has to see its direction before the new string lands. A service publish
  // carries its own step, so code, index and direction come from one fact
  // and cannot be read half-updated.
  property string label: ""
  property int _direction: 1
  property int _pendingDirection: 1
  property bool _armed: false

  function _apply(fact, stepped) {
    const s = fact || Keyboard._layoutFact
    const c = root._codeFor(s.value, s.code)
    const next = root.showFlag ? root._flagFor(c) : c
    if (next === root.label) return
    const step = stepped === true ? Number(s.step) : 0
    // The service reports +1 for next, -1 for prev. SlideSwap's own +1
    // enters from the bottom, so next is inverted to enter from the top.
    const dir = step === 1 ? -1 : step === -1 ? 1
      : (stepped === true ? root._pendingDirection : 1)
    root._direction = dir
    root._pendingDirection = 1
    // Arm BEFORE the text lands: SlideSwap reads `duration` in the turn
    // its `text` flips, so the armed state for this flip must already
    // stand here - the glyph releases it on its `settled` edge, and
    // every `_apply` re-arms before changing `label`. The exception is
    // the first label, a reveal rather than a switch: it stays
    // unarmed at zero travel duration for the collapse animation,
    // then latches armed below for the switches that follow.
    root._armed = root.label !== ""
    root.label = next
    root._armed = true
  }

  Connections {
    target: Keyboard
    function onLayoutPublished(fact) { root._apply(fact, true) }
  }

  Component.onCompleted: root._apply(Keyboard._layoutFact, false)
  onShowFlagChanged: root._apply(Keyboard._layoutFact, false)

  // Collapsible slot (see CollapsibleSlot.qml). bar.slotInset per side
  // (not the fixed sidePad): the zone row has zero gap and an icon-only
  // slot keeps (slot - canvas) / 2 of air at each edge, so the text module
  // boxes itself with the same inset and keeps the conventional
  // inter-module spacing at any bar scale. The slide also carries the idle
  // collapse: the socket has named no layout yet, and a slot holding
  // nothing but two insets is a hole in the bar, so the empty module has to
  // collapse away. A single configured layout collapses it too: there is
  // nothing to switch to, so the module is on by default and appears only
  // once a second layout is added (the service resyncs on config reload).
  // clip keeps the centered glyph inside the shrinking box, so the label is
  // revealed from its own centre rather than sliding off an edge.
  collapseShown: root.label !== "" && Keyboard.layoutCount > 1
  collapseFull: glyph.implicitWidth + BarControl.slotInset * 2

  // The label, centered in the slot exactly like the other bar modules'
  // content. SlideSwap owns the three-layer slidefade; CollapsibleSlot's
  // clip keeps the travel inside the bar.
  SlideSwap {
    id: glyph

    anchors.centerIn: parent
    text: root.label
    direction: root._direction
    // A color-emoji flag's square ink sits above the line-box center in
    // its font; nudge it down one pixel so it is dead center like text.
    verticalOffset: root.showFlag && root.label !== "" ? 1 : 0
    duration: root._armed ? Ui.fastMs : 0
    color: Ui.solid("foreground_0")
    fontSize: Math.round(Ui.fontM * root.textScale)
    fontFamily: Ui.fontFamily
    fontWeight: Font.Normal
  }

  // Release the per-flip arm on the swap's completion edge (the snap
  // path emits it synchronously, so motion-off flips release too);
  // the next `_apply` re-arms before it changes `label`.
  Connections {
    target: glyph
    function onSettled() { root._armed = false }
  }

  // Both buttons run through the click contract, so
  // shell.statusbar.keyboardLayoutLeftClick /...RightClick win over the
  // defaults. The compositor command stays the fallback: an undeclared key
  // resolves to "", and an empty click command must not leave the button
  // inert. The direction is a fallback for compositors that publish no
  // index; a published step always wins over it.
  fillButtons: Qt.LeftButton | Qt.RightButton
  onClicked: mouse => {
    if (mouse.button === Qt.LeftButton) {
      root._pendingDirection = -1
      root.clickCommand("leftClick", "hyprctl switchxkblayout current next")
      return
    }
    if (mouse.button === Qt.RightButton) {
      root._pendingDirection = 1
      root.clickCommand("rightClick", "hyprctl switchxkblayout current prev")
    }
  }
}
