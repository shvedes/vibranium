pragma ComponentBehavior: Bound
import QtQml
import Quickshell
import qs.common
import Vibranium.Common.Context 1.0
import Vibranium.Common.Ui 1.0

// Binds the shared-library context (Vibranium.Common.Context) to the
// shell's own singletons, once, at boot. Shared components read
// VbContext members instead of the shell singletons directly, so this
// file is the one place that knows the shell's objects.
QtObject {
  id: root

  // The host facts the shared components read: the live screen set,
  // the system font family and environment lookup. The bindings stay
  // live, so a screen hotplug or a font change reaches every reader
  // exactly as the direct reads did.
  readonly property QtObject hostAdapter: QtObject {
    property var screens: Quickshell.screens
    property string fontFamily: SystemFont.family
    function env(name) { return Quickshell.env(name) }
  }

  Component.onCompleted: root.bindContext()

  function bindContext() {
    VbContext.theme = Theme
    VbContext.motion = MotionPolicy
    VbContext.icons = Icons
    VbContext.appIcons = AppIcons
    VbContext.paths = Paths
    VbContext.log = Log
    VbContext.settings = Settings
    VbContext.hyprland = HyprlandSettings
    VbContext.host = root.hostAdapter
    VbContext.contextMenu = ContextMenuState
    VbContext.idle = Idle
    VbContext.exec = Exec
  }
}
