pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Host 1.0

// Typed host operations used by this app: notifications go straight to
// org.freedesktop.Notifications, removals through VbHost.removeFile(s),
// detached launches through VbHost.execDetached. QML never spawns a process.
QtObject {
  id: root

  function detached(cmd) {
    try {
      if (!cmd || cmd.length === 0) return false
      return VbHost.execDetached(cmd)
    } catch (e) {
      return false
    }
  }

  function notify(summary, body, options) {
    const o = options || {}
    const actions = o.actions === undefined ? [] : o.actions
    return VbHost.notify(String(summary),
      body === undefined || body === null ? "" : String(body),
      o.icon === undefined ? "" : String(o.icon),
      o.urgency === undefined ? "" : String(o.urgency),
      actions,
      o.timeoutMs === undefined ? -1 : Math.floor(Number(o.timeoutMs)),
      o.app === undefined ? "Vibranium" : String(o.app),
      o.replaceId === undefined ? 0 : Math.floor(Number(o.replaceId)))
  }

  function rm(paths) {
    if (Array.isArray(paths)) return VbHost.removeFiles(paths).ok === true
    if (typeof paths !== "string" || paths === "") return false
    return VbHost.removeFile(paths).ok === true
  }
}
