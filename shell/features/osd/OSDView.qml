pragma ComponentBehavior: Bound

// qmllint disable uncreatable-type
import QtQuick
import Quickshell
import Quickshell.Wayland
import qs.common
import qs.features.osd
import Vibranium.Common.Core 1.0
import Vibranium.Common.Ui 1.0

// OSD surface. Passive, click-through, Overlay layer. The card hugs the
// screen edge named by `shell.osd.position` and sits `shell.osd.offset` px
// away from that same edge: top and bottom center it horizontally, left and
// right center it vertically and rotate it 90 degrees so the meter reads
// along the edge. A power-profile flash ignores that position and is pinned
// to the bottom edge, keeping the same global offset.
// The card body lives in OSDCard.qml. Session-lock surfaces render above
// all layer-shell windows, so this window stays unmapped while the session
// is locked (OSD.desktopSuppressed) and no OSD is shown over the lockscreen.
LayerSurface {
  id: win

  // Primary output only: the OSD answers a keypress the user just made, and
  // the user is looking at the keyboard's own screen's OSD position setting.
  // A second output showing the same meter would be the same number twice.
  screen: Ui.primaryScreen ?? Quickshell.screens[0] ?? null
  // The mapping rule lives with the rest of the OSD's policy (OSD.qml):
  // a payload is up, including its exit fade, and the lock is not
  // suppressing the desktop surface.
  visible: OSD.surfaceVisible

  mask: Region { width: 0; height: 0 }

  surface: "vibranium:hud"
  WlrLayershell.keyboardFocus: WlrKeyboardFocus.None

  // Placement: one slot owns the box the card occupies. A side placement
  // rotates the card, so the box swaps its sides (a 320px-wide card becomes
  // a 320px-tall strip); the card is centered in the box and rotates around
  // its own center, which leaves the two aligned. `offset` is measured from
  // the edge the card hugs, and the clamp keeps it on screen when the
  // offset is pushed past the opposite edge.
  readonly property int margin: 12
  // A profile flash keeps the global offset but not the global edge: the
  // slot below, its clamp and the card's rotation all read these two, so the
  // override needs no second placement path.
  readonly property string placement: OSD.anchoredBottom ? "bottom" : OSD.position
  readonly property bool vertical: !OSD.anchoredBottom && OSD.vertical

  // Placement is in SCREEN coordinates. A mapping layer surface is still at its
  // 100x100 placeholder, so an OSD centred on the surface lands in the
  // top-left corner for the first frame - hidden by the fade, visible with
  // animations off. The screen is known from the binding that chose it.
  // qmllint disable missing-property
  readonly property real screenW: win.screen ? win.screen.width : win.width
  readonly property real screenH: win.screen ? win.screen.height : win.height
  // qmllint enable missing-property

  Item {
    id: slot
    width: win.vertical ? card.height : card.width
    height: win.vertical ? card.width : card.height
    readonly property real freeX: Math.max(0, win.screenW - slot.width)
    readonly property real freeY: Math.max(0, win.screenH - slot.height)
    // Top/bottom: offset from that edge, horizontally centered. Left/right:
    // offset from that edge, vertically centered.
    readonly property real preferredX: win.placement === "right"
      ? slot.freeX - OSD.offset : OSD.offset
    readonly property real preferredY: win.placement === "bottom"
      ? slot.freeY - OSD.offset : OSD.offset
    x: win.vertical
      ? Range.clamp(slot.preferredX, win.margin, Math.max(win.margin, slot.freeX - win.margin))
      : slot.freeX / 2
    y: win.vertical
      ? slot.freeY / 2
      : Range.clamp(slot.preferredY, win.margin, Math.max(win.margin, slot.freeY - win.margin))

    // OSD's own elevation halo on the shared soft profile - declared before
    // the card so it paints behind the themed surface and border. Its opacity
    // tracks the card's so the shadow fades out with the exit fade.
    SoftShadow {
      host: card
      opacity: card.opacity
    }

    OSDCard {
      id: card
      // The card's width runs along the screen edge, so a side placement
      // caps it against the screen height instead of the width.
      maxWidth: Math.max(0, (win.vertical ? win.screenH : win.screenW) - 2 * win.margin)
      // Right reads top-to-bottom, left bottom-to-top: the glyphs face the
      // edge they sit on. Rotation of the reading, not of the geometry.
      rotation: !win.vertical ? 0 : (win.placement === "right" ? 90 : -90)
      transformOrigin: Item.Center
      // The card turns, the icon does not: the label and meter follow the
      // edge, but a speaker or sun glyph has an upright orientation of its
      // own and would read as a tilt there.
      iconRotation: -card.rotation
      // A clockwise turn (right edge) sends the row's leading edge and the
      // meter's 0 mark to the top, so mirror the content there: the glyph
      // and the fill's origin both stay at the bottom of the vertical card.
      mirrored: win.vertical && win.placement === "right"
      x: (slot.width - width) / 2
      y: (slot.height - height) / 2
    }
  }
}
