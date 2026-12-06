// Probe: managed ContextMenu layout, clamping, disabled/separator guards and
// activation. The placement arithmetic is covered by the JS suite; this drives
// the real QML card and its row contract in an event loop.
import QtQuick
import qs.common

Item {
  id: probe

  width: 400
  height: 300

  property int activated: 0

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  ContextMenu {
    id: menu

    managed: true
    boundWidth: probe.width
    boundHeight: probe.height
    entries: [
      { label: "Enabled", icon: "copy", payload: 1 },
      { separator: true, payload: 2 },
      { label: "Disabled", icon: "remove", enabled: false, payload: 3 }
    ]
    onActivated: entry => probe.activated = Number(entry.payload)
  }

  Component.onCompleted: menu.openAt(-20, 500)

  Timer {
    interval: 80
    running: true

    onTriggered: {
      try {
        probe.kv("open", menu.open)
        probe.kv("visible", menu.visible)
        probe.kv("content", menu.contentHeight)
        probe.kv("shown", menu.shownHeight)
        probe.kv("width", menu.width)
        probe.kv("height", menu.height)
        probe.kv("inside", menu.x >= menu.edge
          && menu.y >= menu.edge
          && menu.x + menu.width <= probe.width - menu.edge
          && menu.y + menu.height <= probe.height - menu.edge)
        probe.kv("atEdge", menu.x === menu.edge)

        probe.kv("enabled", menu.activate(menu.entries[0]))
        probe.kv("activated", probe.activated)
        probe.kv("closed", menu.open)

        menu.openAt(10, 10)
        probe.kv("disabled", menu.activate(menu.entries[2]))
        probe.kv("disabledOpen", menu.open)
        probe.kv("separator", menu.activate(menu.entries[1]))
        probe.kv("separatorOpen", menu.open)
        probe.kv("noSeparatorActivation", probe.activated)
        menu.close()
      } catch (e) {
        probe.kv("probe.error", "" + (e && e.message ? e.message : e))
      }
      console.log("##DONE##")
    }
  }
}
