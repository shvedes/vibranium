pragma ComponentBehavior: Bound

import QtQuick
// Aliased because this component is itself called Button and exports that
// name from qs.common: an unaliased import would make the bare name resolve
// back to the wrapper, which instantiates the wrapper with none of the native
// behavior and reports no error at all.
import QtQuick.Controls as Ctl
import Quickshell.Widgets
import qs.common

// Push button with three variants:
//   primary - accent fill, high emphasis
//   outline - accent border and label on transparent ground
//   ghost   - no chrome until pressed
//
// The native button owns the interaction: press and hover state, the enabled
// gate, focus, and keyboard activation. This wrapper owns the shell's side of
// it - the variant tokens, the accent, the label ink, the icon/label row, the
// press scale, and the animation kill switch.
Item {
  id: root

  // "primary" | "outline" | "ghost"
  property string variant: "outline"
  property string label: ""
  // Optional theme icon name rendered before the label.
  property string icon: ""
  // Fill/hover/press hue for the "primary" variant. Defaults to the
  // theme accent; consumers opt into a semantic color (green confirm,
  // blue refresh) without leaving the shared primitive.
  property color accentColor: Ui.solid("accent")
  // Label ink for the outline/ghost variants (primary always knocks out
  // in the background color). Defaults to the theme foreground; overlays
  // on a fixed dark scrim pass white so the label survives any theme.
  property color labelColor: Ui.solid("foreground_0")
  property bool danger: false
  // The ground. Declared here rather than read off the native control's
  // background so a consumer that assigns `color:` replaces the shell's fill
  // instead of assigning to a property the wrapper does not declare.
  property color color: {
    if (root.danger) {
      return root.pressed ? Ui.tint("red", 0.30)
        : root.hovered ? Ui.tint("red", 0.22) : Ui.tint("red", 0.14)
    }
    if (root.variant === "primary") {
      return root.pressed ? Qt.darker(root.accentColor, 1.2)
        : root.hovered ? Qt.lighter(root.accentColor, 1.08) : root.accentColor
    }
    if (root.pressed) return Ui.tint("accent", 0.12)
    if (root.hovered) return Ui.tint("accent", 0.08)
    return "transparent"
  }
  property real radius: RoundingPolicy.radius
  // Optional palette-key border for an outline-style control whose edge has
  // to stay visible while inert. Empty keeps the variant's own edge (the
  // accent outline, or no edge for primary/ghost).
  property string borderKey: ""
  // Horizontal padding either side of the icon/label row, which is what sets
  // the implicit width. Ui.l is the panel-row answer; a dense surface holding
  // short labels of its own (a notification card's action buttons) lowers it.
  property int padH: Ui.l
  // Kill switch: disables color/scale tweens; the final state still
  // lands instantly. Defaults on for standalone consumers off the menu.
  property bool animationsEnabled: true
  // Whether a focused button draws the square focus ring. Pointer actions
  // inside a focus scope (the preset menu's row buttons) opt out; a button a
  // keyboard can Tab to must keep it, because the ring is the only focus
  // indication those ghost and filled variants have.
  property bool focusRing: true
  // Whether native Tab traversal can land on this button. Panels own Tab for
  // their own row traversal, so the default matches the native button's old
  // behavior; standalone surfaces opt in explicitly.
  property bool tabStop: false
  // A player's transport row owns Space. Buttons there opt out of click
  // focus so a speed change cannot turn the next Space into a second click.
  property bool takesFocus: true

  // Two gates, mirroring IconButton. `enabled` is the hard lock: it drops the
  // whole subtree out of the hit-test chain, which also means a disabled
  // button can no longer set a cursor. `actionable` is the soft gate - the
  // button stays in the chain so an inert one can still show the forbidden
  // cursor and still clears its own hover chrome. The guard on `live` is what
  // makes the button inert.
  property bool actionable: true
  readonly property bool live: root.enabled && root.actionable

  readonly property bool pressed: btn.pressed && root.live
  // Qt keeps hovered true over a disabled control, so the shell's ground
  // reads the gated state rather than the raw one.
  readonly property bool hovered: btn.hovered && root.live
  readonly property bool _focused: btn.activeFocus

  signal clicked()

  implicitWidth: row.implicitWidth + 2 * root.padH
  implicitHeight: Ui.buttonHeight
  opacity: root.live ? 1 : 0.45

  scale: root.pressed ? 0.97 : 1

  // Linear on purpose - an eased press scale feels laggy.
  Behavior on scale {
    enabled: root.animationsEnabled
    NumberAnimation {
      duration: Ui.fastMs
    }
  }

  // The pointer: an inert button (the soft `actionable` gate) reads as a
  // refusal. A HoverHandler rather than a MouseArea, because the native
  // control owns the press; the hard `enabled` lock is out of hover delivery
  // and can set no cursor at all.
  HoverHandler {
    cursorShape: root.live ? Qt.ArrowCursor : Qt.ForbiddenCursor
  }

  // The wrapper's OWN clicked signal, not the native one: a consumer's
  // handler is attached here, so this is the edge a consumer of the
  // primitive sees. The native edge re-emits into it from `btn` below.
  Ctl.Button {
    id: btn

    anchors.fill: parent
    // The chrome is full-bleed: the shell's own background and content
    // items replace the style's, so no style padding may sit between them.
    padding: 0
    enabled: root.live
    focusPolicy: root.takesFocus ? Qt.StrongFocus : Qt.NoFocus
    // Panels own Tab for their own row traversal (MenuPanel, PowerMenuPanel,
    // LauncherPanel and ClipboardPanel all route it to a selection move), so
    // the button is not a tab stop by default: a click still focuses it and
    // Space/Enter activate it. A standalone surface opts in with `tabStop`.
    activeFocusOnTab: root.tabStop
    onClicked: if (root.live) root.clicked()

    background: Rectangle {
      color: root.color
      radius: root.radius
      border.width: root.danger || root.borderKey !== "" || root.variant === "outline" ? 1 : 0
      border.color: root.danger
        ? Ui.tint("red", 0.75)
        : root.borderKey !== ""
        ? Ui.tint(root.borderKey, root.hovered ? 0.65 : 0.4)
        : !root.live || root.variant !== "outline"
          ? "transparent"
          : (root.hovered ? Ui.tint("accent", 0.7) : Ui.tint("accent", 0.45))

      Behavior on color {
        enabled: root.animationsEnabled
        ColorAnim {}
      }
      Behavior on border.color {
        enabled: root.animationsEnabled
        ColorAnim {}
      }

      // Focus is Qt's, the ring is the shell's: a control that can take
      // focus has to show it, and the ghost variant carries no other chrome
      // that could. Drawn inside the button, so no geometry moves.
      Rectangle {
        anchors.fill: parent
        z: 1
        color: "transparent"
        border.width: root._focused && root.focusRing ? 1 : 0
        // The ring belongs to the button, not to the theme: a red Cancel with
        // an accent-green focus ring reads as another control's border.
        border.color: root.danger
          ? Qt.lighter(Ui.solid("red"), 1.35)
          : root.variant === "primary"
            ? Qt.lighter(root.accentColor, 1.35) : Ui.tint("accent", 0.9)

        Behavior on border.color {
          enabled: root.animationsEnabled
          ColorAnim {}
        }
      }
    }

    contentItem: Item {
      Row {
        id: row

        anchors.centerIn: parent
        spacing: Ui.s

        // Reserved slot: sized from the configured icon alone, so an in-flight
        // decode cannot collapse the row and shift the label.
        Item {
          visible: root.icon !== ""
          anchors.verticalCenter: parent.verticalCenter
          width: visible ? 14 : 0
          height: visible ? 14 : 0

          IconImage {
            id: btnIcon
            property bool _painted: false
            anchors.centerIn: parent
            // First paint waits for the decoded frame; the latch then keeps
            // the retained raster visible across later source swaps.
            visible: root.icon !== "" && (status === Image.Ready || _painted)
            width: 14
            height: 14
            source: root.icon
            asynchronous: true
            // retain/cache are backing-Image properties (IconImage's
            // documented extension point), not exposed on IconImage itself.
            backer.retainWhileLoading: true
            backer.cache: true
            onStatusChanged: if (status === Image.Ready) btnIcon._painted = true
          }
        }

        Text {
          anchors.verticalCenter: parent.verticalCenter
          text: root.label
          visible: root.label !== ""
          color: root.danger ? Ui.solid("red")
            : root.variant === "primary" ? Theme.color("background_0") : root.labelColor
          font.pixelSize: Ui.fontS
          font.family: Ui.fontFamily
          font.bold: root.variant === "primary" || root.danger
          textFormat: Text.PlainText
        }
      }
    }
  }
}
