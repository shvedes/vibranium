pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0

// Generic chip / pill used inside text fields (launcher mode indicator,
// filter tags, etc). Extracted from the former AppLauncher ModeChip so
// InputField embeds it for the launcher's mode-chip presentation.
//
// The default contract is display-only, exactly as before: no internal
// MouseArea exists and no signal fires, so every existing consumer keeps
// the hit-test chain it had. `interactive` is the opt-in exception for a
// chip that IS the click surface (a style-panel family, the downloader's
// tool chips): only then does a Loader instantiate the sole internal
// MouseArea, mirroring CheckBox.interactive - the area is the topmost
// accepting area over the chip, an accepted press is consumed there, and
// activating emits `clicked` without touching `selected` (the owner
// writes its own state, as a CheckBox owner writes back in toggled).
// While interactive is on the chip is a Button for assistive tools, and
// hover lifts an unselected boxed edge to the selected tint; a disabled
// chip emits nothing and shows no hover lift. `selected` semantics are
// unchanged in both modes.
Rectangle {
  id: root

  property string text: ""
  // Palette key the chip's selected and tinted states ride. Empty keeps the
  // shell accent (the launcher's mode chip); the playlist's quality row names
  // one leaf per tier so a cap is recognisable before its label is read.
  property string colorKey: ""
  // Optional themed icon (name in assets/icons, recolored through the live
  // palette); rendered left of the text, or alone when text is empty
  // (icon-only chip).
  property string iconName: ""
  // Optional colored image URL for the icon slot (e.g. a search engine logo).
  // Painted as shipped, never recolored; takes precedence over iconName.
  property string iconSource: ""
  property string iconColorKey: "foreground_1"
  property bool selected: false
  // Opt-in self-click. False (the default for every display consumer)
  // instantiates no MouseArea and emits nothing.
  property bool interactive: false

  signal clicked()

  function _activate() {
    if (!root.interactive || !root.enabled) return
    root.clicked()
  }

  // Pointer state for the hover lift, written only by the interactive
  // MouseArea below; gated by `interactive`/`enabled` again in _liveHover
  // so a stale value left by an unloaded area can never paint.
  property bool _hovered: false
  readonly property bool _liveHover: root.interactive && root.enabled
    && root._hovered
  // Type scale for the label (and, through it, the icon). Dense consumers -
  // the playlist's quality row - pass the small size so the chip reads as
  // chrome beside a section cap rather than as a button of its own.
  property int fontSize: Ui.fontM
  // Pill chrome (background + border + padding). Unboxed chips render as
  // bare inline content - icon/label only - for search-field mode
  // indicators that should read as part of the text, not a badge.
  property bool boxed: true

  // Icon squares up against the text's font height so it sits optically
  // centered with the label at any font size.
  readonly property real iconSize: label.implicitHeight + 2
  // Window DPR for rasterizing a colored iconSource at physical pixels.
  readonly property real _dpr: {
    const w = Window.window
    const dpr = w ? w.devicePixelRatio : 0
    return typeof dpr === "number" && isFinite(dpr) && dpr > 0 ? dpr : 1
  }
  readonly property real _iconSourceSide: Math.ceil(root.iconSize * root._dpr)
  readonly property bool hasIcon: root.iconSource !== "" || root.iconName !== ""

  readonly property real contentW: hasIcon
    ? iconSize + (label.visible ? Ui.s : 0) + label.implicitWidth
    : label.implicitWidth

  readonly property string accentKey: root.colorKey !== "" ? root.colorKey : "accent"

  implicitWidth: contentW > 0 ? contentW + (boxed ? 2 * Ui.s : 0) : 0
  implicitHeight: label.implicitHeight + 8
  radius: RoundingPolicy.radius
  color: root.boxed ? (root.selected ? Ui.tint(root.accentKey, 0.12)
    : root.colorKey !== "" ? Ui.tint(root.accentKey, 0.07)
    : Ui.tint("background_2", 1)) : "transparent"
  border.width: root.boxed ? 1 : 0
  border.color: root.selected || root._liveHover ? Ui.tint(root.accentKey, 0.45)
    : root.colorKey !== "" ? Ui.tint(root.accentKey, 0.3)
    : Ui.tint("background_3", 1)

  Accessible.role: root.interactive ? Accessible.Button : Accessible.NoRole
  Accessible.name: root.text
  Accessible.onPressAction: root._activate()

  Behavior on color { ColorAnim {} }
  Behavior on border.color { ColorAnim {} }

  Row {
    anchors.centerIn: parent
    spacing: Ui.s

    // Lefthand glyph: the library crossfade, trading opacity on
    // iconName flips while the slot holds iconSize throughout. A colored
    // iconSource suppresses the themed glyph and paints in the same slot.
    CrossfadeIcon {
      name: root.iconSource === "" ? root.iconName : ""
      colorKey: root.iconColorKey
      size: root.iconSize
    }

    Image {
      visible: root.iconSource !== ""
      width: root.iconSize
      height: root.iconSize
      source: root.iconSource
      sourceSize: Qt.size(root._iconSourceSide, root._iconSourceSide)
      fillMode: Image.PreserveAspectFit
      smooth: true
      asynchronous: false
      cache: true
    }

    Text {
      id: label
      visible: root.text !== ""
      text: root.text
      color: root.selected ? Ui.tint(root.accentKey, 1)
        : root.colorKey !== "" ? Ui.tint(root.accentKey, 0.9)
        : Ui.tint("foreground_1", 0.75)
      font.pixelSize: root.fontSize
      font.family: Ui.fontFamily
      font.bold: root.selected
      textFormat: Text.PlainText
    }
  }

  // Exists only while `interactive`; see the header. Declared last so the
  // label row stays the first painted child, as before.
  Loader {
    active: root.interactive
    anchors.fill: parent

    sourceComponent: Component {
      MouseArea {
        anchors.fill: parent
        enabled: root.enabled
        hoverEnabled: true
        cursorShape: Qt.ArrowCursor
        propagateComposedEvents: false
        onContainsMouseChanged: root._hovered = containsMouse
        onClicked: root._activate()
      }
    }
  }
}
