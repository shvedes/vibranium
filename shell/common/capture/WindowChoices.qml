pragma Singleton
pragma ComponentBehavior: Bound
import QtQml
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.common
import "ShotLib.js" as ShotLib
import Vibranium.Common.Ui 1.0

// Live window-choice projection for the capture picker surfaces: the
// capturable windows on a screen's active workspace as one projection
// over Hyprland facts, decided by ShotLib. The picker views keep `live`
// set while mapped; the stacking-order socket refresh runs only then.
QtObject {
  id: root

  property bool live: false
  property var _windowStack: null

  function _targetScreen() {
    const focused = Hyprland.focusedMonitor
    if (focused !== null && focused !== undefined) {
      const s = ShotLib.pickFocusedScreen(Ui.validScreens, screen => {
        const m = Hyprland.monitorFor(screen)
        return m !== null && m !== undefined ? m : null
      }, focused.id)
      if (s !== null) return s
    }
    return Ui.primaryScreen
  }

  // The capturable windows on `screen`'s active workspace. This function
  // only supplies the compositor facts; ShotLib.windowChoices owns the
  // decision.
  function windowChoices(screen) {
    const target = screen !== null && screen !== undefined ? screen : root._targetScreen()
    let monitor = null
    try {
      monitor = target !== null && target !== undefined ? Hyprland.monitorFor(target) : null
    } catch (e) { monitor = null }
    const monX = monitor !== null && monitor !== undefined ? Number(monitor.x) || 0 : 0
    const monY = monitor !== null && monitor !== undefined ? Number(monitor.y) || 0 : 0
    const monId = monitor !== null && monitor !== undefined ? Number(monitor.id) : -1
    let workspaceId = -1
    if (monitor !== null && monitor !== undefined
      && monitor.activeWorkspace !== null && monitor.activeWorkspace !== undefined
      && monitor.activeWorkspace.id !== undefined) {
      workspaceId = Number(monitor.activeWorkspace.id)
    } else {
      const focused = Hyprland.focusedWorkspace
      if (focused !== null && focused !== undefined && focused.id !== undefined) {
        workspaceId = Number(focused.id)
      }
    }
    const vals = Hyprland.toplevels !== null && Hyprland.toplevels !== undefined
      ? (Hyprland.toplevels.values ?? []) : []
    const borderPx = Math.max(0, Math.round(Number(HyprlandSettings.value("hypr.general.border_size")) || 0))
    const border = HyprlandSettings.value("hypr.decoration.border_part_of_window") === true
      ? borderPx : 0
    const outW = target !== null && target !== undefined ? Number(target.width) || 0 : 0
    const outH = target !== null && target !== undefined ? Number(target.height) || 0 : 0
    const records = root._windowStack ?? ShotLib.windowRecords(vals)
    return ShotLib.windowChoices(records, monX, monY, monId,
      workspaceId, outW, outH, border)
  }

  onLiveChanged: {
    if (root.live) return
    windowStackSocket.connected = false
    root._windowStack = null
  }

  // Quickshell updates existing toplevels in place. Read the ordered
  // response directly to keep the compositor's stacking order.
  property Socket _windowStackSocket: Socket {
    id: windowStackSocket

    path: Hyprland.requestSocketPath
    onConnectedChanged: {
      if (!connected) return
      windowStackSocket.write("j/clients")
      windowStackSocket.flush()
    }

    parser: StdioCollector {
      waitForEnd: false
      onDataChanged: {
        if (!root.live) return
        let clients
        try {
          clients = JSON.parse(text)
        } catch (_error) {
          return
        }
        if (!Array.isArray(clients)) return
        root._windowStack = clients.map(client => ShotLib.windowRecord({
          lastIpcObject: client,
          address: String(client.address ?? "").replace(/^0x/i, "")
        }))
        windowStackSocket.connected = false
      }
    }
  }

  function _refreshWindowChoices() {
    Hyprland.refreshToplevels()
    Hyprland.refreshMonitors()
    Hyprland.refreshWorkspaces()
    if (root.live && windowStackSocket.path !== "") windowStackSocket.connected = true
  }

  property Timer _refreshTimer: Timer {
    interval: 250
    repeat: true
    running: root.live
    onTriggered: root._refreshWindowChoices()
  }
}
