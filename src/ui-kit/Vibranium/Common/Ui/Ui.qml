pragma Singleton

import QtQml
import Vibranium.Common.Context 1.0
import Vibranium.Common.Ui 1.0
import "../Core/math/Color.js" as Color

// Shared design tokens for ui primitives: spacing, text sizes, control
// heights and standard animation timings. Components bind through here so
// a tweak propagates without touching every consumer.
QtObject {
  id: root

  // Real screens. Placeholder screens that appear on wakeup carry an empty
  // name / 0 size and must be filtered out of every per-screen surface;
  // `validScreens` is the live host screens view (VbContext.host.screens;
  // it notifies on its own, no caching beyond the property),
  // `primaryScreen` the first valid
  // one. Every view binds the screen set through here rather than
  // re-filtering the host screens by hand.
  readonly property var validScreens: (VbContext.host?.screens ?? []).filter(s => String(s.name ?? "") !== "" && s.width > 0)
  readonly property var primaryScreen: root.validScreens[0] ?? null
  // Screen set changes (dock/undock, wakeup): one event line so a look
  // at the journal shows which outputs the shell lays out on.

  // Spacing scale.
  readonly property int s: 8
  readonly property int m: 12
  // A page row's selection bar runs to the row's full bottom, while nested
  // cursor bars stop at their slot's bottom. Reserve this much extra below
  // an open page slot so both kinds of bar leave the same breathing.
  readonly property int dropdownBarPad: s
  readonly property int l: 16
  readonly property int xl: 20

  // Text scale. Dense list UIs live between fontXs and fontL.
  readonly property int fontXs: 10
  readonly property int fontS: 11
  readonly property int fontM: 12
  readonly property int fontL: 13
  // Card title (bold headline).
  readonly property int fontCardTitle: 14

  // System GTK font family, provided by the host context.
  readonly property string fontFamily: VbContext.host?.fontFamily ?? "Sans"

  // Masked password echo, shared by every secret prompt (PasswordBox's
  // per-glyph display for lockscreen/polkit, InputField's native Password
  // mode for the wifi passphrase). One token so the echo reads the same
  // everywhere and changes in exactly one place.
  readonly property string passwordEcho: "*"

  // Bar icon tokens (Omarchy-style barScaleWithFont/iconSlot/iconCanvas):
  // every bar icon lives in a fixed outer slot and paints in a smaller
  // optical canvas, so all icons carry uniform visual weight and there is
  // one place to change sizing. The slot is the hit/click target - constant
  // across glyphs; the canvas is the area the glyph actually paints in.
  // When barScaleWithFont is on, both multiply by fontScale so the whole
  // bar grows coherently with the font. fontScale defaults to 1 (Vibranium
  // has no user font-size scaling yet); it is the single hook Icon.qml and
  // IconButton.qml read, so bumping it regrows slot + canvas together.
  // Sizing rule: the canvas paints at ~0.54 of the reference bar height
  // (14px on the 26px reference bar) - large enough to read at a glance,
  // small enough to leave breathing room top and bottom. The slot stays
  // larger (27) so hit targets and inter-module rhythm never shrink with
  // the glyph: to resize icons, retune the canvas against that ratio,
  // never the bar height.
  readonly property real barIconSlot: 27
  readonly property real barIconCanvas: 14
  readonly property bool barScaleWithFont: true
  readonly property real fontScale: 1

  // Control heights.
  readonly property int buttonHeight: 28
  readonly property int inputHeight: 32

  // Tooltip policy. Every hint in the shell reads these through
  // common/ui/ToolTip, so the hover delay, the anchor gap, the border inset and
  // the content cap move together rather than per surface. A consumer with a
  // legitimate reason (a dense toolbar, a deliberately narrow chip) overrides
  // one property on its instance; the rest of the system stays on these.
  readonly property int toolTipDelay: 350
  readonly property int toolTipGap: 6
  readonly property int toolTipEdge: 10
  readonly property int toolTipMaxWidth: 260
  readonly property int expandMs: MotionPolicy.scaled(140)
  // One refresh per burst of bus events: logind emits several signals for a
  // single state change, and a CUPS submit fires JobCreated + JobState +
  // printer events. Shared so both services coalesce at the same cadence.
  readonly property int coalesceMs: 250

  // The rhythm of every pointer-driven menu in the tree: the tray's DBusMenu,
  // the wallpaper's context menu and the media player's, all three drawn by
  // the shared ContextMenu type. 26px leaves a 16px glyph and a 12px label
  // room above and below without the text touching the row's edges; `menuPad`
  // is the inset from the card's own edge to the rows - 8px, because that edge
  // is a 1px hairline now and 10 left the rows floating inside it - and
  // `menuRowGap` is the empty space BETWEEN rows, enough that one row's hover
  // fill never touches its neighbour.
  readonly property int menuRowH: 26
  readonly property int menuRowGap: 2
  readonly property int menuPad: 8
  // A divider's own height: the 1px hairline centered in 10px, with the row
  // gap on each side as well, so it never sits flush against a hover fill.
  readonly property int menuSepH: 10

  // Row / chrome metrics (merged from MenuUi for single-token source).
  readonly property int rowMinH: 34
  readonly property int rowPadV: 7
  readonly property int barW: 54
  readonly property int barH: 6
  readonly property int barGap: 8
  readonly property int filterH: rowMinH
  // Width of the widgets a row carries on its right, and of the icon it
  // carries on its left. These are read by the WIDGET (Entry's toggle
  // pill, chevrons and option mark; the row's Icon) and by the card that
  // reserves the space for them from the model, before a single row
  // exists. Two numbers for one box is how a reservation and the row it
  // was made for drift apart and the card ends up a few pixels short of
  // the row it is sizing.
  readonly property int toggleW: 32
  readonly property int chevronW: 16
  readonly property int optMarkW: 14
  readonly property int rowIconW: 20
  // A group child's glyph sits a step down from a row's: the child line is
  // shorter than an entry and the icon is the only furniture it carries on
  // the left. GroupRow paints at this size and MenuWidth reserves it.
  readonly property int childIconW: 16
  readonly property int outerPad: 14
  readonly property int listTopGap: 10
  readonly property int emptyMinH: 140
  readonly property int resizeMs: MotionPolicy.scaled(160)
  readonly property int defWidth: 420
  // Card width floor. A content-sized card stops being a card somewhere
  // below this: the filter field and a row's own chrome lose the room that
  // makes them read as one surface, and a page whose rows are all short
  // (an entry page of six submenus) opens as a strip. Small enough that a
  // page sized by its rows never reaches it - it exists for the pages that
  // would otherwise open narrower than that strip.
  readonly property int cardMinW: 250
  readonly property int cardBorder: 2

  // List instantiation policy (see common/ui/List): lists with fewer
  // rows than this instantiate every delegate, so layout is exact and
  // wrap seats never traverse estimates (estimate resolution ratchets
  // originY once per lap - the growing top gap). Covers every small
  // panel (launcher ~54, clipboard ~20, pass ~50) with headroom; 4-digit
  // walls stay estimated. A cost cap in rows, the unit cost scales with.
  readonly property int listFullRows: 150
  // Buffer that always covers a small list whole: picked far above any
  // sub-150-row content (~7500px) so every delegate instantiates from
  // the first frames, no convergence through estimate updates.
  readonly property int listFullBuffer: 100000

  // Durations shared by press/expansion feedback. The numbers are the designed
  // default rhythm; MotionPolicy.scaled applies the user's motion pace to each
  // token without touching the curves.
  readonly property int fastMs: MotionPolicy.scaled(120)
  // Grace beat for view-driven glides whose end is not an observable edge:
  // ListView's add/remove-displaced transitions and the menu's opacity
  // slides. The panel's row-motion latch waits this long as well, so the
  // fit never measures a row that is still being displaced. One token keeps
  // all three clocks at the same source instead of copying a margin.
  readonly property int fastGraceMs: MotionPolicy.duration(fastMs) + 20
  // Dropdown unfold velocity (see common/ui/DropdownSlot): slots open at
  // constant speed instead of constant time, so a 60px description snaps
  // in at the fastMs floor while a 400px option wall takes the slowMs
  // cap. Same OutCubic language as every other tween; the List content
  // tween already works this way (scrollVpx), slots just never got one.
  // The pace divides into the velocity: Fast raises it, Slow lowers it, and
  // the fastMs/slowMs clamps remain paced with the rest of the tokens.
  readonly property int slotVpx: Math.round(1000 / MotionPolicy.speedScale)
  readonly property int normalMs: MotionPolicy.scaled(180)
  readonly property int slowMs: MotionPolicy.scaled(260)

  // Indicator-layer animation periods (Icons/Icon indicator framework).
  // Blink is a hard attention flash, pulse is a slow pending breathe. Both
  // ride the same motion pace as the transition tokens; neither is gated.
  readonly property int blinkMs: MotionPolicy.scaled(600)
  readonly property int pulseMs: MotionPolicy.scaled(1400)

  // Visual helpers.
  readonly property real disabledOpacity: 0.45
  readonly property real dimmedOpacity: 0.55
  // The full-surface pickers (theme, wallpa) dim the desktop harder than
  // the menu scrim does: their deck is the only thing meant to read on the
  // surface, so the backdrop is pushed further toward black. This multiplies
  // the user's menu dim level - never brightening their choice - and the
  // consumers clamp the result at fully opaque. One token so both pickers
  // stay in lockstep.
  readonly property real pickerDimFactor: 1.4

  // Palette color softened by alpha. The theme color lookup answers every key from its
  // fallback map - an unknown key is "#000000", never undefined - so there is
  // no pending state to guard here and the lookup is always a real color.
  function tint(key, a) {
    return Qt.alpha(VbContext.theme.color(key), a)
  }

  // Solid palette lookup. Same contract as tint: the value is always a
  // color string, so a boot frame paints the fallback rather than nothing.
  function solid(key) {
    return VbContext.theme.color(key)
  }

  // The palette color that is `t` of the way from one leaf to another.
  //
  // A tint of the shell's own background by the shell's own red is a palette
  // decision, so it is made out of the palette rather than out of a color
  // chosen here: the blend follows the theme. `t` is the share of the SECOND
  // leaf - 0 is the first leaf, 1 is the second - and the result is opaque,
  // because the leaves are.
  //
  // A blend that cannot be made (a leaf that is not a color) leaves the first
  // leaf alone rather than inventing a third one.
  function mix(keyA, keyB, t) {
    const mixed = Color.mix(VbContext.theme.color(keyA), VbContext.theme.color(keyB), t)
    return mixed === "" ? root.solid(keyA) : mixed
  }

  // A tracker-backed model's value list, or [] while the tracker itself is
  // absent. The bar modules read their device sets through this fold, so the
  // two-step null guard has one home instead of one copy per module.
  function trackerValues(tracker) {
    return tracker && tracker.values ? tracker.values : []
  }

  // Alpha helper that guards void inputs (e.g. a color lookup before the palette lands).
  function alpha(c, a) {
    if (c === undefined || c === "" || c === null) return "transparent"
    return Qt.alpha(c, a)
  }

  // Card geometry helpers re-exported for declarative panels (no JS import needed).
  function chromeHeight(outerPad, filterH, listTopGap) {
    if (listTopGap === undefined) listTopGap = root.listTopGap
    if (filterH === undefined) filterH = root.filterH
    if (outerPad === undefined) outerPad = root.outerPad
    return 2 * outerPad + filterH + listTopGap
  }

  function availHeight(maxHeight, chromeH) {
    const v = maxHeight - chromeH
    return v > 0 ? v : 0
  }

  function cardHeight(chromeH, contentH, hardMax) {
    const v = chromeH + contentH
    return v < hardMax ? v : hardMax
  }
}
