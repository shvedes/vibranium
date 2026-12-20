pragma ComponentBehavior: Bound

import QtQuick
// Aliased because qs.common exports the wrapper Button: an unaliased
// QtQuick.Controls import would leave the bare name ambiguous between the
// native control and the wrapper (see Button.qml).
import QtQuick.Controls as Ctl
import Vibranium.Common.Ui 1.0
import Vibranium.Common.Context 1.0

// Dropdown action button: flat, corners follow RoundingPolicy, hover- and
// `accent` coloured (accent for connect/disconnect, red for forget), sized
// for in-dropdown rows. Used inside the shared DropdownSlot by the network
// and bluetooth islands.
//
// The native button owns the interaction - press and hover state, the
// enabled gate, focus, and Space/Enter activation - the same control
// Button.qml hosts, so disabled is a full state here too: the native gate
// refuses presses while this wrapper fades to Ui.disabledOpacity and drops
// the hover/press fills. The wrapper owns the shell's side: the accent
// chrome, the label, the animated press scale, and the focus ring.
//
// Sizing: the height is Ui.buttonHeight. The implicit width is the label
// plus Ui.l of padding per side (Button's padH default, the panel-row
// answer), so an unsized instance fits its text and an empty one is
// padding only; every current consumer assigns its own width, which
// overrides this.
//
// Keyboard: a click does not park focus by default (see `takesFocus`
// below), so the pointer-island behaviour is unchanged, but a keyboard
// surface can opt in to focus and Tab traversal explicitly.
Item {
  id: root

  property string text: ""
  property color accent: VbContext.theme.color("red")
  // Whether a press may park focus on the button, leaving Space/Enter to
  // re-activate it. Defaults false, unlike Button: these are pointer-island
  // destructive verbs, and a clicked forget/disconnect must not capture
  // the next Space. Keyboard surfaces opt in explicitly.
  property bool takesFocus: false
  // Whether Tab traversal may land on this button. Default off, mirroring
  // Button: the islands are pointer surfaces and own their keyboard model.
  property bool tabStop: false

  // The ground, declared here rather than read off the native control's
  // background so a consumer that assigns `color:` replaces the shell's
  // fill (the Button/IconButton contract). Resting is transparent; hover
  // and press wash with the accent, exactly as the previous chrome did.
  property color color: {
    if (!root.enabled) return "transparent"
    if (root.pressed) return Ui.alpha(root.accent, 0.2)
    if (root.hovered) return Ui.alpha(root.accent, 0.12)
    return "transparent"
  }
  property real radius: RoundingPolicy.radius

  readonly property bool pressed: btn.pressed && root.enabled
  // Qt can keep hovered true over a disabled control, so the chrome reads
  // the gated state rather than the raw one.
  readonly property bool hovered: btn.hovered && root.enabled
  readonly property bool _focused: btn.activeFocus

  signal clicked()

  implicitWidth: label.implicitWidth + 2 * Ui.l
  implicitHeight: Ui.buttonHeight
  opacity: root.enabled ? 1 : Ui.disabledOpacity

  scale: root.pressed ? 0.97 : 1

  // Animated press scale, matching Button's 0.97 treatment. Glide carries
  // no `ms` override (its MotionPolicy duration gate is internal, see
  // Glide.qml/ColorAnim.qml), so the Behavior itself is gated on the policy.
  Behavior on scale {
    enabled: MotionPolicy.enabled
    Glide {}
  }

  // The pointer cursor (the Button/IconButton pattern): a live button
  // reads as clickable, an inert one as a refusal. A HoverHandler, because
  // the native control owns the press; the hard `enabled` lock is out of
  // hover delivery and can set no cursor at all.
  HoverHandler {
    cursorShape: root.enabled ? Qt.PointingHandCursor : Qt.ForbiddenCursor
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
    enabled: root.enabled
    // `tabStop` implies focusable: a NoFocus control could never receive
    // the Tab it opted into, so the opt-in would be a dead property.
    focusPolicy: root.takesFocus || root.tabStop ? Qt.StrongFocus : Qt.NoFocus
    activeFocusOnTab: root.tabStop
    Accessible.role: Accessible.Button
    Accessible.name: root.text
    onClicked: if (root.enabled) root.clicked()

    background: Rectangle {
      color: root.color
      radius: root.radius
      border.width: 1
      // Hover tightens the edge (0.45 resting/disabled, 0.7 hovered),
      // as the old chrome did; `hovered` is already gated on `enabled`.
      border.color: Ui.alpha(root.accent, root.hovered ? 0.7 : 0.45)

      Behavior on color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }
      Behavior on border.color {
        enabled: MotionPolicy.enabled
        ColorAnim {}
      }

      // Focus is Qt's, the ring is the shell's (Button.qml pattern): drawn
      // inside the button in the button's own accent, so no geometry moves.
      // Dormant by default (`takesFocus: false`); it paints once a keyboard
      // surface opts in and the button actually holds focus.
      Rectangle {
        anchors.fill: parent
        z: 1
        color: "transparent"
        radius: root.radius
        border.width: root._focused ? 1 : 0
        border.color: Qt.lighter(root.accent, 1.35)

        Behavior on border.color {
          enabled: MotionPolicy.enabled
          ColorAnim {}
        }
      }
    }

    contentItem: Item {
      Text {
        id: label

        anchors.centerIn: parent
        text: root.text
        visible: root.text !== ""
        color: root.accent
        font.pixelSize: Ui.fontS
        font.family: Ui.fontFamily
        font.bold: true
        textFormat: Text.PlainText
      }
    }
  }
}
