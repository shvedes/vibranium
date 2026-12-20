pragma ComponentBehavior: Bound
import QtQuick
import Quickshell
import qs.common
import qs.features.pickers.theme
import Vibranium.Common.Ui 1.0

// Theme picker overlay. Every screen gets the dimming scrim; the panel
// loader's `active` is bound to `win.primary` alone, so the picker tree is
// built on the primary screen only, where it stays attached across
// open/close cycles.
//
// The panel fills the surface: the deck is a horizontal run of 16:9 cards
// that needs the screen's width, not a card-shaped box, and the dim behind
// it is the whole point of the overlay.
Variants {
  model: Ui.validScreens
  OverlayWindow {
    id: win
    required property ShellScreen modelData

    screen: modelData

    // The deck's share of THIS screen, owned by the shared ceiling so the
    // reason lives in one place. See ScreenCeiling.
    ScreenCeiling {
      id: ceiling
      screen: win.modelData
      fraction: 0.78
      growthFraction: 0.94
    }

    visible: ThemePicker.visible
    overlayOpen: ThemePicker.isOpen
    primary: modelData === Ui.primaryScreen
    // The scrim is inseparable from these full-surface overlays: follow the
    // dim level but ignore the menu scrim on/off toggle. Push it further than
    // the menu scrim so only the deck reads on the surface.
    dim: Math.min(1, Settings.menuDimLevel * Ui.pickerDimFactor)
    wlrNamespace: "vibranium:modal"
    onCloseRequested: ThemePicker.close()

    Loader {
      anchors.fill: parent
      active: win.primary
      sourceComponent: themePickerPanelComp
    }

    Component {
      id: themePickerPanelComp

      ThemePickerPanel {
        anchors.fill: parent
        visible: win.primary
        // The screen, not this window: the window is the surface the deck is
        // painted on, so its height is the screen's and never a number this
        // panel's own size feeds back into.
        maxHeight: ceiling.maxHeight
        hardMaxHeight: ceiling.hardMaxHeight
      }
    }
  }
}
