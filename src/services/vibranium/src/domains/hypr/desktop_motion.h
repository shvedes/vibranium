#pragma once

// Desktop-wide reduced-motion sync for the hypr.animations.enabled switch.
//
// Writes the conventional settings third-party toolkits read:
//   - gtk-3.0/settings.ini and gtk-4.0/settings.ini: gtk-enable-animations
//     (GTK 4 also gtk-interface-reduced-motion)
//   - org.gnome.desktop.interface enable-animations and
//     org.gnome.desktop.a11y.interface reduced-motion through GIO GSettings
//   - kdeglobals [KDE] AnimationDurationFactor (0 = instant)
//
// Every target is best effort and independent: a missing toolkit schema or
// unwritable file never blocks the Hyprland transaction itself.

#include "store/paths.h"

namespace vb::motion {

void syncDesktopMotion(const Paths &paths, bool enabled);

} // namespace vb::motion
