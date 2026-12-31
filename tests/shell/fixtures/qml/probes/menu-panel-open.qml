import QtQuick
import Quickshell
import qs.common
import qs.features.menu

// Offscreen probe that opens the real MenuPanel with a minimal inline bundle
// and reads back the box geometry and the card's shown edge.
Item {
  id: probe
  width: 420
  height: 640

  property string error: ""
  property bool finished: false
  property int ticks: 0
  property real boxWidth: -1
  property real boxHeight: -1
  property bool shown: false
  property bool menuOpen: false

  function kv(key, value) {
    console.log("##KV## " + key + "=" + String(value).replace(/\n/g, "\\n"))
  }

  function bundle() {
    return {
      entry: "main",
      pages: [{
        id: "main", title: "Main", items: [
          { id: "a", type: "action", label: "A", command: "true" },
          { id: "b", type: "action", label: "B", command: "true" }
        ]
      }]
    }
  }

  function finish() {
    if (finished) return
    finished = true
    boxWidth = panel.listBox ? panel.listBox.width : -1
    boxHeight = panel.listBox ? panel.listBox.height : -1
    shown = panel.shown
    menuOpen = Menu.open
    kv("error", error)
    kv("open", menuOpen)
    kv("boxWidth", boxWidth)
    kv("boxHeight", boxHeight)
    kv("shown", shown)
    Menu.close()
    console.log("##DONE##")
  }

  MenuPanel {
    id: panel
    maxHeight: 600
    hardMaxHeight: 1200
  }

  Timer {
    interval: 50
    repeat: true
    running: true
    onTriggered: {
      if (probe.finished) return
      probe.ticks++
      if (probe.error !== "" || probe.ticks > 40) {
        probe.finish()
        return
      }
      if (Menu.open && panel.shown && panel.listBox && panel.listBox.width > 0)
        probe.finish()
    }
  }

  Component.onCompleted: {
    try {
      Menu.panel = panel
      Menu.probeSource = panel
      if (!Menu.openJson(JSON.stringify(bundle())))
        error = "openJson returned false"
    } catch (e) {
      error = "" + (e && e.message ? e.message : e)
    }
  }
}
