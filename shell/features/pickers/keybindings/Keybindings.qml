pragma Singleton
pragma ComponentBehavior: Bound

// qmllint disable signal-handler-parameters
import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.common
import "../../../common/text/UnitIpc.js" as UnitIpc

Singleton {
  id: root

  readonly property string tag: "keybindings"
  property var rows: []
  property bool scanError: false
  property bool _rescan: false
  property Window _window: null

  Component {
    id: windowComponent

    KeybindingsWindow {
      rows: root.rows
      scanError: root.scanError
      scanning: scan.running
    }
  }

  Component.onCompleted: {
    IpcRouter.register("keybindings", root, {
      "keybindings.open": function () { return ipc.open() },
      "keybindings.close": function () { return ipc.close() },
      "keybindings.toggle": function () { return ipc.toggle() },
      "keybindings.refresh": function () { return ipc.refresh() },
      "keybindings.status": function () { return ipc.status() },
      "keybindings.ping": function () { return ipc.ping() }
    })
    Registry.offer("keybindings", {
      title: "Keybindings",
      description: "View Hyprland keybindings",
      verbNames: [
        "close",
        "open",
        "refresh",
        "toggle",
        "status",
        "help",
        "ping",
      ]
    })
    // Registry.call routes runCall specs ("keybindings open") here;
    // offer() alone only feeds the IPC manifest.
    Registry.register("keybindings", root)
    Hyprland.rawEvent.connect(root.onRawEvent)
  }
  Component.onDestruction: {
    IpcRouter.unregister("keybindings", root)
    Hyprland.rawEvent.disconnect(root.onRawEvent)
    Registry.unregister("keybindings")
  }

  Process {
    id: scan

    command: ["hyprctl", "-j", "binds"]
    stdout: StdioCollector { id: scanOutput }

    onExited: code => {
      if (code === 0) root._applyScan(scanOutput.text)
      else root.scanError = true

      if (root._rescan) {
        root._rescan = false
        Qt.callLater(root._scan)
      }
    }
  }

  function _scan() {
    if (scan.running) root._rescan = true
    else scan.running = true
  }

  function _modName(mask) {
    const modifiers = [
      [64, "Super"], [1, "Shift"], [4, "Ctrl"], [8, "Alt"],
      [2, "Caps Lock"], [16, "Mod2"], [32, "Mod3"], [128, "Mod5"]
    ]
    return modifiers.filter(([bit]) => Number(mask) & bit).map(([, name]) => name).join(" + ")
  }

  function _bindingWarning(submap, dispatcher, description) {
    if (submap !== "") {
      return "This shortcut requires " + submap + " submap mode"
    }

    // Lua callbacks expose "__lua" as their dispatcher, so use the stock
    // descriptions for those binds and dispatcher names for config binds.
    if (/^(togglegroup|moveintoorcreategroup)$/.test(dispatcher)
        || /^(Toggle group$|Merge window into group\b)/i.test(description)) {
      return "Window group management\nThis shortcut is available in normal mode and can create a group."
    }
    if (/^(changegroupactive|moveintogroup|moveoutofgroup|movegroupwindow|lockactivegroup|lockgroups|denywindowfromgroup)$/.test(dispatcher)
        || /^(Group:|Eject window from group$|Lock \/ unlock active group$)/i.test(description)) {
      return "This shortcut requires an active window group"
    }
    return ""
  }

  function _applyScan(text) {
    let binds
    try {
      binds = JSON.parse(text)
    } catch (e) {
      root.scanError = true
      return
    }
    if (!Array.isArray(binds)) {
      root.scanError = true
      return
    }

    const rows = []
    for (const b of binds) {
      const key = String(b.key ?? "")
      const desc = String(b.description ?? "")
      const keycode = Number(b.keycode || 0)
      let k = key
      if (k === "" && keycode !== 0) k = "code:" + keycode
      // Normalize mouse and scroll naming (same as the script).
      k = k.replace(/mouse_down/g, "Scroll down")
        .replace(/mouse_up/g, "Scroll up")
        .replace(/mouse:272/g, "Left click")
        .replace(/mouse:273/g, "Right click")
      const mod = root._modName(b.modmask)
      const keys = [...mod.split(" + "), k].filter(Boolean)
      if (keys.length === 0) keys.push("Any key")
      // Action: the description when set, else dispatcher + arg (exec
      // prefix stripped, like the script's awk pass). `__lua` with a
      // numeric arg is an internal Lua callback pointer, not a command:
      // label the two stock mouse gestures and mark any other
      // undescribed one honestly instead of printing "__lua N".
      let action = desc
      const dispatcher = String(b.dispatcher ?? "")
      const arg = String(b.arg ?? "").replace(/^uwsm app -- /, "")
      if (action === "") {
        if (dispatcher === "__lua") {
          if (k === "Left click") action = "Drag window"
          else if (k === "Right click") action = "Resize window"
          else action = "Custom action"
        } else if (dispatcher === "exec") action = arg
        else action = (dispatcher + " " + arg).trim()
      }
      const submap = String(b.submap ?? "")
      rows.push({
        keys: keys,
        combo: keys.join(" + "),
        action: action || dispatcher,
        submap: submap,
        warning: root._bindingWarning(submap, dispatcher, desc),
        specialKey: key.startsWith("XF86") ? key : ""
      })
    }
    rows.sort((a, b) => a.combo.localeCompare(b.combo)
      || a.submap.localeCompare(b.submap) || a.action.localeCompare(b.action))
    root.rows = rows
    root.scanError = false
  }

  function open() {
    if (!root._window) root._window = windowComponent.createObject(root)
    if (!root._window.visible) {
      root._window.show()
      root._scan()
    }
    root._window.requestActivate()
    return "ok"
  }

  function close() {
    if (root._window) root._window.hide()
    return "ok"
  }

  function toggle() {
    return root._window?.visible ? root.close() : root.open()
  }

  function refresh() {
    root._scan()
    return "ok"
  }

  function onRawEvent(event) {
    if (event?.name === "configreloaded") root.refresh()
  }

  function status() {
    return JSON.stringify({
      cached: root.rows.length,
      open: root._window?.visible ? root.tag : ""
    })
  }

  IpcHandler {
    id: ipc
    target: "keybindings"
    function help(command: string): string {
      return UnitIpc.help("keybindings", "Keybindings", "View Hyprland keybindings", [
        { name: "close", help: "hide the cheatsheet" },
        { name: "open", help: "show the cheatsheet" },
        { name: "refresh", help: "rescan hyprland binds" },
        { name: "toggle", help: "show/hide" },
      ], command)
    }
    function ping(): string { return "pong" }
    function open(): string { return root.open() }
    function close(): string { return root.close() }
    function toggle(): string { return root.toggle() }
    function refresh(): string { return root.refresh() }
    function status(): string { return root.status() }
  }
}
