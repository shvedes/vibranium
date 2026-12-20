pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Shared checkbox: 14px box, corners follow RoundingPolicy, accent fill
// with centered checkmark.
//
// The default contract is visual-only and unchanged: no internal
// MouseArea exists, and the parent owns the click (a delegate row
// surface, a header surface, or a ZebraRow band). The box's two
// placements disagree about who owns that click - a package delegate
// paints this box above the row's own click surface, a header paints
// its click surface above the box - and a self-toggling control serves
// only the first of those. Measured with synthesized input on both
// orders, a native CheckBox in the delegate's position takes the click
// and leaves the row at zero clicks, and the same click in the header's
// position reaches the header area and never reaches the control. The
// size policy, the accent fill, the checkmark and the border tint stay
// here for the reason the interaction does.
//
// `interactive` is the opt-in exception for a box that IS the click
// surface (Downloader's embed-thumbnail and header ticks). Only then
// does a Loader instantiate the sole internal MouseArea, so a
// visual-only instance gains no hit item at all and its row's press
// delivery is bit-for-bit what it was. When the area exists it is the
// topmost accepting MouseArea over the box: MouseArea exclusivity plus
// the default `propagateComposedEvents: false` mean an accepted press
// is consumed there and never also reaches a parent row's MouseArea,
// so coexistence needs no propagation opt-in. Activation flips
// `checked` first and only then emits `toggled`; flipping assigns
// the property, which ends any consumer binding on it (the measured
// native-Switch pitfall in Toggle.qml), so a consumer that binds
// `checked` to owner state and writes the owner in `onToggled`
// re-establishes the binding there (`Qt.binding`, as ContextMenu does)
// or leaves the box self-owned with the owner following `checked`.
//
// Checked state is a fade, not a swap. One progress value drives the fill,
// the border tint and the checkmark together, so an interrupted toggle
// (rapid clicks, a model refresh, disabled motion) always lands on the
// value the application actually holds. The property starts at its checked value,
// so construction paints the correct state without an entrance animation.
Rectangle {
  id: root

  property bool checked: false
  // Opt-in self-toggle. False (the default for every clickable-row
  // consumer) instantiates no MouseArea and emits nothing.
  property bool interactive: false
  // Optional size override for non-list contexts; 0 means 14px default.
  property real size: 0
  readonly property real boxSize: root.size > 0 ? root.size : 14

  signal toggled()

  function _activate() {
    if (!root.interactive || !root.enabled) return
    root.checked = !root.checked
    root.toggled()
  }

  // 0 unchecked, 1 checked. A Behavior rather than a parallel animation
  // because the binding is the authority: every change retargets from the
  // value currently on screen, and the disabled policy snaps it in one tick.
  // Privately writable for the Behavior alone - a Behavior cannot ride a
  // read-only property (see SliderRow's `_shownRatio`) - and derived
  // solely from `checked`; no consumer in the tree reads or writes it.
  property real _reveal: root.checked ? 1 : 0
  Behavior on _reveal {
    enabled: MotionPolicy.enabled
    NumberAnimation { duration: Ui.fastMs; easing.type: Easing.OutCubic }
  }

  readonly property color _accent: Ui.solid("accent")
  readonly property color _idleBorder: Ui.tint("foreground_1", 0.45)
  // Color.mix drops alpha, so the two border tones are blended channel by
  // channel here to keep the idle tint's 0.45 weight through the fade.
  readonly property color _border: {
    const idle = root._idleBorder
    const accent = root._accent
    const t = Math.max(0, Math.min(1, root._reveal))
    return Qt.rgba(idle.r + (accent.r - idle.r) * t,
                   idle.g + (accent.g - idle.g) * t,
                   idle.b + (accent.b - idle.b) * t,
                   idle.a + (accent.a - idle.a) * t)
  }

  Accessible.role: root.interactive ? Accessible.CheckBox : Accessible.NoRole
  Accessible.checked: root.checked
  Accessible.onPressAction: root._activate()

  implicitWidth: root.boxSize
  implicitHeight: root.boxSize
  width: root.boxSize
  height: root.boxSize
  // Disabled presentation derives from `enabled`. A consumer that
  // assigns `opacity:` itself (SystemUpdates' 0.35-based tones) replaces
  // this binding wholesale and keeps its own dimming, exactly as before.
  opacity: root.enabled ? 1 : Ui.disabledOpacity
  radius: RoundingPolicy.radius
  // The accent fill and the border share the reveal progress, so an
  // interrupted toggle never leaves the box half-filled with the wrong
  // border. Alpha zero is visually transparent, exactly as before.
  color: Qt.rgba(root._accent.r, root._accent.g, root._accent.b, root._reveal)
  border.width: 1
  border.color: root._border

  Text {
    visible: root._reveal > 0.001
    anchors.centerIn: parent
    text: "\u2713"
    color: Ui.solid("background_0")
    font.pixelSize: Ui.fontL
    font.bold: true
    opacity: root._reveal
    textFormat: Text.PlainText
  }

  // Exists only while `interactive`; see the header. Declared last so
  // the mark stays the first painted child, as before.
  Loader {
    active: root.interactive
    anchors.fill: parent

    sourceComponent: Component {
      MouseArea {
        anchors.fill: parent
        enabled: root.enabled
        cursorShape: Qt.PointingHandCursor
        propagateComposedEvents: false
        onClicked: root._activate()
      }
    }
  }
}
