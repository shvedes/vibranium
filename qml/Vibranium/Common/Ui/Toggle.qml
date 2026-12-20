pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Switch control: track with a sliding thumb - corners follow RoundingPolicy.
// The switch is state-externalized:
// `checked` is only ever READ here; clicks and toggle emit toggled
// with the requested state and the owner writes it back through its
// binding (service-backed rows keep their binding alive that way).
// `dimmed` fades the control for guard-disabled rows without breaking
// the visual link to the real state.
//
// The interaction stays here because the state does. A native Switch
// cannot hold state the owner owns: a click writes the control's own
// `checked`, and that write ends the binding which tracked the owner, so
// an owner which refuses or defers the write - an adapter that will not
// disable, a profile write that has not landed - leaves the control
// showing the request instead of the state, and the QML write which puts
// the binding back has to rebuild it on every click. Measured on a native
// Switch with `checked` bound to an owner holding false: one click, and
// the control reads true and stays there.
//
// Keys are owned a level up as well. The menu dispatches Space and Enter
// through one key sink and re-asserts focus to it on every path, so a
// focusable switch inside a row would take keys the panel routes to the
// current row. `focusable` is therefore opt-in and off by default: only
// a standalone surface that owns its Tab order sets it, and only then
// does the switch take Tab focus, paint Button's focus ring, and answer
// Space/Return/Enter through the same toggle as a click. Press and
// hover are unreached the same way: this control has no hover state to
// fill, and every default consumer is a pointer-driven island or a menu
// row. Which is also why `checked` stays read-only here, `enabled_`
// keeps its name, and toggled(bool) carries the requested state in place
// of a native signal with no argument.
//
// Motion rides one progress, `_k` (0 = off, 1 = on): the thumb seat and
// both colors are bindings derived from it, so an interrupted flip can
// never leave the thumb parked at one end over the other end's track.
// At the endpoints the derivation returns the exact colors the three
// former parallel tweens landed on (see `_thumbColor` for the
// alpha-carrying thumb, the one `Ui.mix` cannot express).
Item {
  id: root

  property bool checked: false
  // When false, interaction does nothing; visuals keep following `checked`.
  property bool enabled_: true
  // Same as enabled_ but renders faded.
  property bool dimmed: false
  // Kill switch: disables the `_k` tween; state still lands
  // instantly. Defaults on for standalone consumers off the menu.
  property bool animationsEnabled: true
  // Opt-in keyboard parity: Tab stop, Space/Return/Enter activation and
  // a focus ring, all through toggle. Off by default (see header).
  property bool focusable: false

  // The one live gate every read of `enabled_`/`dimmed` goes through:
  // toggle and the cursor refuse press exactly when the control is
  // faded, and the shadow follows the same verdict. Fading keys off the
  // negation, so an `enabled_` inert switch (no current consumer sets
  // one) now fades like a dimmed one instead of staying bright.
  readonly property bool _live: root.enabled_ && !root.dimmed

  // The pill is the surface, so callers that recolor a Toggle keep working
  // through these aliases now that its root is an Item.
  property alias color: pill.color
  property alias radius: pill.radius

  signal toggled(bool checked)

  function toggle() {
    if (!root._live) return
    root.toggled(!root.checked)
  }

  // The single animated progress. Privately writable for the Behavior
  // alone (a Behavior cannot ride a read-only property, see SliderRow),
  // derived solely from the externally owned `checked`, and starting at
  // its value so construction paints the settled state with no entrance
  // tween. Glide keeps the MotionPolicy gate inside its duration.
  property real _k: root.checked ? 1 : 0
  Behavior on _k {
    enabled: root.animationsEnabled
    Glide { ms: Ui.fastMs }
  }

  // The thumb's two seats as colors, blended channel by channel - alpha
  // included - because `Ui.mix`/`Color.mix` drops alpha and the off
  // seat is a 0.6 tint (the same reason CheckBox blends its border by
  // hand). The endpoint branches return the two source colors
  // themselves, so `_k` at rest is bit-for-bit the old `checked ? on:
  // off` bindings, with no floating-point interpolation at the endpoints.
  readonly property color _thumbOff: Ui.tint("foreground_1", 0.6)
  readonly property color _thumbOn: VbContext.theme.color("background_0")
  readonly property color _thumbColor: {
    const t = Math.max(0, Math.min(1, root._k))
    if (t <= 0) return root._thumbOff
    if (t >= 1) return root._thumbOn
    const off = root._thumbOff
    const on = root._thumbOn
    return Qt.rgba(off.r + (on.r - off.r) * t,
                   off.g + (on.g - off.g) * t,
                   off.b + (on.b - off.b) * t,
                   off.a + (on.a - off.a) * t)
  }

  // Ui.toggleW, not a literal: a card that sizes a row from the model has to
  // reserve this pill's width before any row exists, and it reserves it
  // from the same token this widget draws itself from.
  implicitWidth: Ui.toggleW
  implicitHeight: 16
  activeFocusOnTab: root.focusable
  opacity: root._live ? 1 : Ui.disabledOpacity

  Keys.onPressed: function(event) {
    if (!root.focusable) return
    if (event.key === Qt.Key_Space || event.key === Qt.Key_Return
        || event.key === Qt.Key_Enter) {
      event.accepted = true
      // A held key auto-repeats; a switch must not flip-flop with it.
      if (!event.isAutoRepeat) root.toggle()
    }
  }

  Accessible.role: root.focusable ? Accessible.Switch : Accessible.NoRole
  Accessible.checked: root.checked
  Accessible.onPressAction: root.toggle()

  // The same elevation as a nested dropdown or a notice, declared before the
  // pill so the halo paints behind its surface. A grayed-out switch is inert,
  // so it casts no shadow at all.
  SoftShadow {
    host: pill
    visible: pill.visible && root._live
  }

  Rectangle {
    id: pill

    anchors.fill: parent
    radius: RoundingPolicy.radius
    // Both seats are opaque palette leaves, so the pill is the one place
    // `Ui.mix` expresses the `_k` blend directly: `_k` 0 is
    // `background_3`, 1 is `accent`, exactly the old checked ternary.
    color: Ui.mix("background_3", "accent", root._k)

    Rectangle {
      id: thumb

      // Linear in `_k` between the two seats the old ternary named:
      // 2 at `_k` 0, `root.width - width - 2` at `_k` 1.
      x: 2 + (root.width - width - 4) * root._k
      anchors.verticalCenter: parent.verticalCenter
      width: 12
      height: 12
      radius: RoundingPolicy.radius
      color: root._thumbColor
    }

    // Button's ring, sized to the pill: drawn inside the surface so no
    // geometry moves, and only while a `focusable` switch holds focus.
    Rectangle {
      anchors.fill: parent
      z: 1
      color: "transparent"
      radius: pill.radius
      border.width: root.focusable && root.activeFocus ? 1 : 0
      border.color: Ui.tint("accent", 0.9)
    }
  }

  MouseArea {
    anchors.fill: parent
    // The gate rides `toggle` rather than the area: a disabled area takes no
    // hover, and an inert switch would then never show the forbidden cursor.
    hoverEnabled: true
    cursorShape: root._live ? Qt.PointingHandCursor : Qt.ForbiddenCursor
    onPressed: if (root.focusable) root.forceActiveFocus()
    onClicked: {
      root.toggle()
    }
  }
}
