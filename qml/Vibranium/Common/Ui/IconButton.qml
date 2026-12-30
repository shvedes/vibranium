pragma ComponentBehavior: Bound

import QtQuick
// Aliased because this component is itself called IconButton and exports that
// name from qs.common: an unaliased import would make the bare name resolve
// back to the wrap, which instantiates the wrapper with none of the native
// behavior and reports no error at all.
import QtQuick.Controls as Ctl
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Icon button with two content modes sharing one fixed outer slot,
// corners follow RoundingPolicy, so the hover/click target stays constant across what the button shows:
//
// name / colorKey - an SVG from the shipped set, rendered by Icon.qml at
// the bar's optical canvas and rasterized at device
// pixel ratio (crisp at every screen scale).
// glyph - a text glyph for dense chrome (menu steppers, micro
// actions in boxes), sized to the XS font.
//
// Icon mode sizes the slot from the bar tokens (Ui.barIconSlot /
// Ui.barIconCanvas) so the whole bar grows coherently with the font when
// Ui.barScaleWithFont is on; glyph mode keeps a fixed 16px micro-button.
// `iconSize` overrides the glyph paint size inside a custom
// slot; `faint` gives the slot a whisper of fill. Hover washes the fill
// and tightens the border, press tints both with the accent; disabled
// states fade. `forceHover` pins the hovered look on without a cursor
// (armed two-press confirms).
//
// Persistent toggle state follows Button's state model: fill/border
// resolve !live > pressed > selected > hovered > base, with `selected`
// explicitly live-gated, so a selected-but-off slot paints its base
// under the disabled opacity and is never brightened by it. Selected
// paints at the pressed/bright level (accent tint 0.15 fill; solid
// accent border on a non-flat slot, hovered strength on a `borderKey`
// slot, no border on a flat slot) and, like `bright`, tints a text
// glyph accent without swapping the icon raster - `hoverColorKey` and
// the `_hoverMix` crossfade stay hover-only, so a consumer that wants
// the selected icon itself recoloured sets `colorKey` from its own
// toggle state. `bright` is the legacy spelling of that same
// persistent highlight (focus-mode and menu toggles): it paints
// exactly as before, ungated by `live`, and binding both paints the
// same level - there is no second tier. Prefer `selected` for new
// toggles. Corners have one knob, `cornerRadius`.
//
// The native button owns the interaction: press and hover state, the enabled
// gate, focus, and keyboard activation. This wrapper owns the shell's side of
// it - the two content modes, the slot tokens, the hover/press fills, the
// tooltip bubble, the press scale, the animation kill switch, and the split
// between the hard `enabled` lock and the soft `actionable` gate.
Item {
  id: root

  property string name: ""
  property string colorKey: "foreground_0"
  // Optional second icon colour for the hovered state. The neutral and hover
  // rasters crossfade so a cached icon never pops between two colours.
  property string hoverColorKey: ""
  property string accentKey: ""
  property int dimTiers: 0
  property string glyph: ""
  property string glyphColorKey: "foreground_1"
  property bool bright: false
  // Persistent toggle state (Button.selected parity), live-gated in every
  // derivation below. See the header for how it relates to `bright`.
  property bool selected: false
  // Faint neutral fill instead of transparent ground: reads as a button,
  // not a bare rectangle outline. Opt-in so dense chrome stays flat.
  property bool faint: false
  // Bespoke glyph size for the embedded Icon (0 = the bar tokens). Lets a
  // resized slot keep generous internal gaps instead of a scaled-up glyph.
  property real iconSize: 0
  property real iconOpacity: 1
  // Spin the glyph while an action is in flight (Button parity:
  // consumers swap `name` to a refresh glyph and set this).
  // MotionPolicy-gated like Button's own spin.
  property bool iconSpinning: false
  // Pad variant (opt-in island pads, the Now Playing controls): bespoke
  // outer slot (0 = the token sizes below), rounded corners, no border.
  // Defaults keep every existing consumer pixel-identical.
  property real slotSize: 0
  property real cornerRadius: RoundingPolicy.radius
  property bool flat: false
  // Optional border in a theme key, for a chip that has to read as a bounded
  // control. Empty keeps the corner-mode default, which is no border on a
  // flat slot and the neutral edge otherwise.
  property string borderKey: ""
  // Kill switch: disables color/border/scale tweens; the final state
  // still lands instantly. Follows the Button lib contract.
  property bool animationsEnabled: true
  // Two gates, and the split is the point. `enabled` is the hard lock: it
  // drops the whole subtree out of the hit-test chain, which also means a
  // disabled button can no longer set a cursor. `actionable` is the soft
  // gate - the button stays in the chain so an inert one can still show
  // the forbidden cursor and still clears its own hover chrome; the
  // HoverHandler below is what puts that cursor on the pointer. The guard
  // on `live` is what makes the button inert. Same split the annotation
  // tool grid's buttons use.
  property bool actionable: true
  readonly property bool live: root.enabled && root.actionable
  // Hover hint, opt-in: a shared tooltip while the cursor rests on the
  // button (island icon-only buttons). Empty (default) disables it entirely.
  // `tipSide` keeps the historical leftward bubble for buttons at the end of
  // a row; the library flips it when the window edge leaves no room. `tipHost`
  // selects a stable layer when the button's own subtree is clipped or
  // transformed - null uses the window's content item.
  property string tipText: ""
  // Why the button is inert, shown instead of tipText while the soft
  // gate refuses clicks (ContextMenu/Dropdown `disabledTip` parity).
  // Empty keeps an inert button hint-free, as before.
  property string disabledTip: ""
  property string tipSide: "left"
  property Item tipHost: null
  // Suppress the hint while a popup this button opened is expanded (the
  // shared ToolTip contract); the owner binds its popup's open state.
  property bool tipSuppressed: false
  // Force the hovered look without a cursor (two-press confirms show
  // their armed state this way). Never triggers the hover bubble.
  property bool forceHover: false
  // Whether Tab traversal may land on this button. Panels own Tab for
  // their own row traversal, so the default is off (Button parity): a
  // click still focuses it and Space/Enter activate it. Opting in alone
  // is a working opt-in - `tabStop` implies focusable below, exactly as
  // DropdownButton's fixed version does.
  property bool tabStop: false
  // Transport buttons in a player must not retain keyboard focus after a
  // click: Space belongs to the player, not to the button the pointer left
  // behind. NoFocus keeps a press from parking focus while leaving the
  // button's mouse edge untouched. The default stays true, matching
  // Button, so click-focus behaviour is unchanged for existing consumers.
  property bool takesFocus: true
  // Whether a focused slot wears the accent ring (Button.focusRing parity).
  // Transport rows opt out: a bordered accent pill among flat neighbours
  // reads as a different kind of control after the first click.
  property bool focusRing: true

  readonly property bool iconMode: root.name !== ""
  // One progress value drives both rasters. Animating the two opacities
  // independently lets equal-duration tweens drift; deriving both from this
  // mix keeps the crossfade exact and leaves iconOpacity itself immediate.
  readonly property bool _hasHoverColor: root.iconMode && root.hoverColorKey !== ""
  property real _hoverMix: root._hasHoverColor && root.hovered ? 1 : 0

  Behavior on _hoverMix {
    enabled: root.animationsEnabled && root._hasHoverColor
    Glide {}
  }

  // The ground. Declared here rather than read off the native control's
  // background so a consumer that assigns `color:` (the history rows do)
  // still replaces the shell's fill.
  property color color: root.pressed ? Ui.tint("accent", 0.15)
    : root.bright || (root.live && root.selected) ? Ui.tint("accent", 0.15)
    : root.hovered ? Ui.tint("foreground_1", 0.12)
    : root.faint ? Ui.tint("foreground_1", 0.07) : "transparent"

  readonly property bool pressed: btn.pressed && root.live
  // A context menu open anywhere makes button hover inert shell-
  // wide (ContextMenuState, published by the ContextMenu type):
  // covered buttons must not wash under an open menu. forceHover
  // (armed two-press confirms) is not a cursor hover and keeps
  // painting.
  readonly property bool hovered: ((btn.hovered && !VbContext.contextMenu.anyOpen)
    || root.forceHover) && root.live
  readonly property bool _focused: btn.activeFocus

  signal clicked()

  // Icon mode: the embedded icon's neutral default slot. Glyph mode: a
  // fixed 16px micro-button (menu steppers keep their dense size).
  readonly property real targetSize: root.slotSize > 0 ? root.slotSize
    : root.iconMode ? icon.implicitWidth : 16

  width: root.targetSize
  height: root.targetSize
  // Soft-disabled fade (Button parity): derives from `live`, the soft
  // `actionable` gate, not the hard `enabled` lock alone. A consumer that
  // assigns `opacity:` itself (the Now Playing pads) replaces this
  // binding wholesale and is unaffected.
  opacity: root.live ? 1 : Ui.disabledOpacity

  // Press push (the Button lib contract): 0.97 while held, linear back.
  scale: root.pressed ? 0.97 : 1

  // Linear on purpose - an eased press scale feels laggy.
  Behavior on scale {
    enabled: root.animationsEnabled
    NumberAnimation {
      duration: Ui.fastMs
    }
  }

  // The interaction edges. `hovered` and `pressed` are already gated through
  // `live` above, so a disabled button logs no hover at all.

  // The wrapper's OWN clicked signal, not the native one: a consumer's
  // handler is attached here, so this is the edge a consumer of the
  // primitive sees. The native edge re-emits into it from `btn` below.

  // The pointer: a live slot keeps the arrow, an inert one (the soft
  // `actionable` gate) as a refusal. A HoverHandler rather than a MouseArea,
  // because an area over the native button takes the press with it - the area
  // is a sibling of the button, not an ancestor, so the button never sees the
  // click. The hard `enabled` lock is out of hover delivery entirely and can
  // set no cursor at all.
  HoverHandler {
    cursorShape: root.live ? Qt.ArrowCursor : Qt.ForbiddenCursor
  }

  Ctl.Button {
    id: btn

    anchors.fill: parent
    // The chrome is full-bleed: the shell's own background and content
    // items replace the style's, so no style padding may sit between them.
    padding: 0
    enabled: root.enabled
    // `tabStop` implies focusable: a NoFocus control could never receive
    // the Tab it opted into, so the opt-in would be a dead property
    // (DropdownButton's fixed version).
    focusPolicy: root.takesFocus || root.tabStop ? Qt.StrongFocus : Qt.NoFocus
    // Panels own Tab for their own row traversal, so the button is not a
    // tab stop by default: a click still focuses it and Space/Enter
    // activate it. A standalone surface opts in with `tabStop`.
    activeFocusOnTab: root.tabStop
    onClicked: if (root.live) root.clicked()

    background: Rectangle {
      // Hover wash sits between the faint ground and the pressed/accent
      // state; the border tightens with it. Both tween through the shared
      // anims below, like every other hoverable chrome in the shell.
      color: root.color
      radius: root.cornerRadius
      border.width: root.borderKey !== "" ? 1 : (root.flat ? 0 : 1)
      // Focus is Qt's, the ring is the shell's: the accent border is the
      // ring this control has always worn, so a focused slot reads the
      // accent a press does, and a flat slot still shows focus in its fill.
      // Selected rides the same tiers: hovered strength on a `borderKey`
      // edge, solid accent on the non-flat edge, fill-only when flat
      // (the `bright` flat precedent).
      border.color: root.borderKey !== ""
        ? Ui.tint(root.borderKey,
            root.hovered || (root.live && root.selected) ? 0.55 : 0.3)
        : root.flat
          ? (root._focused && root.focusRing ? Ui.tint("accent", 0.15) : "transparent")
          : root.bright || root.pressed || (root._focused && root.focusRing)
            || (root.live && root.selected) ? VbContext.theme.color("accent")
          : root.hovered ? Ui.tint("foreground_1", 0.7)
          : Ui.tint("foreground_1", 0.4)

      Behavior on color {
        enabled: root.animationsEnabled
        ColorAnim {}
      }
      Behavior on border.color {
        enabled: root.animationsEnabled
        ColorAnim {}
      }
    }

    contentItem: Item {
      CrossfadeIcon {
        id: icon

        visible: root.iconMode
        anchors.centerIn: parent
        name: root.name
        colorKey: root.colorKey
        accentKey: root.accentKey
        dimTiers: root.dimTiers
        size: root.iconSize
        opacity: root.iconOpacity * (1 - root._hoverMix)
      }

      NumberAnimation {
        target: icon
        property: "rotation"
        from: 0
        to: 360
        duration: 1000
        loops: Animation.Infinite
        running: icon.visible && root.iconSpinning && MotionPolicy.enabled
        onRunningChanged: if (!running) icon.rotation = 0
      }

      Text {
        anchors.centerIn: parent
        visible: !root.iconMode
        text: root.glyph
        color: root.bright || (root.live && root.selected)
          ? VbContext.theme.color("accent") : VbContext.theme.color(root.glyphColorKey)
        font.pixelSize: root.iconSize > 0 ? root.iconSize : Ui.fontXs
        font.family: Ui.fontFamily
        textFormat: Text.PlainText
      }

      Loader {
        active: root._hasHoverColor
        anchors.centerIn: parent
        sourceComponent: Icon {
          objectName: "iconButtonHoverIcon"
          name: root.name
          colorKey: root.hoverColorKey
          accentKey: root.accentKey
          dimTiers: root.dimTiers
          size: root.iconSize
          opacity: root.iconOpacity * root._hoverMix
        }
      }
    }
  }

  // The hint request. The library owns the delay, fade, placement and
  // lifetime; this button only says what the hint contains and when it is
  // requested. The gate is the native hovered rather than root.hovered,
  // because the armed look is not a cursor: forceHover paints the fill
  // without popping a bubble.
  readonly property string _effectiveTip: root.live
    ? root.tipText : root.disabledTip
  readonly property bool tipRequested: btn.hovered && root._effectiveTip !== ""
  // Held through the close fade without reading the Loader's item from the
  // active binding (reading `item` there made the binding loop on hover).
  property bool _tipHeld: false
  onTipRequestedChanged: if (root.tipRequested) root._tipHeld = true

  // Demand-loaded: a ToolTip evaluates its anchor placement on
  // every ancestor geometry change, so an always-instantiated one
  // per button made long lists pay per scroll frame for hints
  // nobody is hovering. Created on hover, kept alive until its
  // fade-out lands (opacity back to 0 releases it).
  Loader {
    id: tipLoader

    active: root.tipRequested || root._tipHeld
    onItemChanged: {
      if (tipLoader.item === null && !root.tipRequested)
        root._tipHeld = false
    }

    sourceComponent: Component {
      ToolTip {
        host: root.tipHost
        anchorItem: root
        text: root._effectiveTip
        side: root.tipSide
        open: root.tipRequested
        suppressed: root.tipSuppressed
        maxWidth: 240
        onOpacityChanged: {
          if (opacity > 0)
            root._tipHeld = true
          else if (!root.tipRequested)
            root._tipHeld = false
        }
      }
    }
  }
}
