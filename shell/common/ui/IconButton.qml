pragma ComponentBehavior: Bound

import QtQuick
// Aliased because this component is itself called IconButton and exports that
// name from qs.common: an unaliased import would make the bare name resolve
// back to the wrapper, which instantiates the wrapper with none of the native
// behavior and reports no error at all.
import QtQuick.Controls as Ctl
import qs.common

// Icon button with two content modes sharing one fixed outer slot,
// corners follow RoundingPolicy, so the hover/click target stays constant across what the button shows:
//
//   name / colorKey - an SVG from the shipped set, rendered by Icon.qml at
//                     the bar's optical canvas and rasterized at device
//                     pixel ratio (crisp at every screen scale).
//   glyph           - a text glyph for dense chrome (menu steppers, micro
//                     actions in boxes), sized to the XS font.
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
  // Faint neutral fill instead of transparent ground: reads as a button,
  // not a bare rectangle outline. Opt-in so dense chrome stays flat.
  property bool faint: false
  // Bespoke glyph size for the embedded Icon (0 = the bar tokens). Lets a
  // resized slot keep generous internal gaps instead of a scaled-up glyph.
  property real iconSize: 0
  property real iconOpacity: 1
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
  property string tipSide: "left"
  property Item tipHost: null
  // Force the hovered look without a cursor (two-press confirms show
  // their armed state this way). Never triggers the hover bubble.
  property bool forceHover: false
  // Transport buttons in a player must not retain keyboard focus after a
  // click: Space belongs to the player, not to the button the pointer left
  // behind. NoFocus keeps a press from parking focus while leaving the
  // button's mouse edge untouched.
  property bool takesFocus: true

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
  property color color: root.bright || root.pressed ? Ui.tint("accent", 0.15)
    : root.hovered ? Ui.tint("foreground_1", 0.12)
    : root.faint ? Ui.tint("foreground_1", 0.07) : "transparent"
  // A Rectangle's radius is the shell's own knob; on the wrapper it is just
  // another property, still bound to the corner radius every consumer
  // assigns, so both names keep working.
  property real radius: root.cornerRadius

  readonly property bool pressed: btn.pressed && root.live
  readonly property bool hovered: (btn.hovered || root.forceHover) && root.live
  readonly property bool _focused: btn.activeFocus

  signal clicked()

  // Icon mode: the embedded icon's neutral default slot. Glyph mode: a
  // fixed 16px micro-button (menu steppers keep their dense size).
  readonly property real targetSize: root.slotSize > 0 ? root.slotSize
    : root.iconMode ? icon.implicitWidth : 16

  width: root.targetSize
  height: root.targetSize
  opacity: root.enabled ? 1 : 0.4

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

  // The pointer: a live slot reads as a click, an inert one (the soft
  // `actionable` gate) as a refusal. A HoverHandler rather than a MouseArea,
  // because an area over the native button takes the press with it - the area
  // is a sibling of the button, not an ancestor, so the button never sees the
  // click. The hard `enabled` lock is out of hover delivery entirely and can
  // set no cursor at all.
  HoverHandler {
    cursorShape: root.live ? Qt.PointingHandCursor : Qt.ForbiddenCursor
  }

  Ctl.Button {
    id: btn

    anchors.fill: parent
    // The chrome is full-bleed: the shell's own background and content
    // items replace the style's, so no style padding may sit between them.
    padding: 0
    enabled: root.enabled
    focusPolicy: root.takesFocus ? Qt.StrongFocus : Qt.NoFocus
    // Panels own Tab for their own row traversal, so the button takes focus
    // but is not a tab stop: a click still focuses it and Space/Enter
    // activate it.
    activeFocusOnTab: false
    onClicked: if (root.live) root.clicked()

    background: Rectangle {
      // Hover wash sits between the faint ground and the pressed/accent
      // state; the border tightens with it. Both tween through the shared
      // anims below, like every other hoverable chrome in the shell.
      color: root.color
      radius: root.radius
      border.width: root.borderKey !== "" ? 1 : (root.flat ? 0 : 1)
      // Focus is Qt's, the ring is the shell's: the accent border is the
      // ring this control has always worn, so a focused slot reads the
      // accent a press does, and a flat slot still shows focus in its fill.
      border.color: root.borderKey !== ""
        ? Ui.tint(root.borderKey, root.hovered ? 0.55 : 0.3)
        : root.flat
          ? (root._focused ? Ui.tint("accent", 0.15) : "transparent")
          : root.bright || root.pressed || root._focused ? Theme.color("accent")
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

      Text {
        anchors.centerIn: parent
        visible: !root.iconMode
        text: root.glyph
        color: root.bright ? Theme.color("accent") : Theme.color(root.glyphColorKey)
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
  readonly property bool tipRequested: btn.hovered && root.tipText !== ""
    && root.live

  ToolTip {
    host: root.tipHost
    anchorItem: root
    text: root.tipText
    side: root.tipSide
    open: root.tipRequested
    maxWidth: 240
  }
}
