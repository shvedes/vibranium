// Probe: shared ContextMenu layout, clamping, disabled/separator guards and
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

  function findAll(item, name, out) {
    if (item === null || item === undefined) return out
    if (item.objectName === name) out.push(item)
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) probe.findAll(kids[i], name, out)
    return out
  }

  ContextMenu {
    id: menu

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

        // The separator owns a row's worth of breathing: its own box, the row
        // gap on both sides, and a hairline inset from both edges.
        const rows = probe.findAll(menu, "contextMenuRow", [])
        const flick = probe.findAll(menu, "contextMenuFlick", [])[0] ?? null
        const seps = probe.findAll(menu, "contextMenuSeparator", [])
        const sep = seps.length === 1 ? seps[0] : null

        // A row is at least as wide as its content and the column is exactly
        // the widest row: truncating that fractional width to an int used to
        // leave the widest row wider than the Flickable and clip its right
        // hover border off the card.
        probe.kv("rowsFitViewport", flick !== null && rows.length > 0
          && rows.every(row => row.width <= flick.width + 0.001))
        const line = sep !== null
          ? probe.findAll(sep, "contextMenuSeparatorLine", [])[0] ?? null : null
        probe.kv("separatorOwnsHeight", sep !== null
          && sep.height === menu.separatorHeight && menu.separatorHeight > 1)
        probe.kv("separatorGaps", sep !== null && rows.length === 2
          && Math.abs(rows[0].y + rows[0].height + menu.rowGap - sep.y) < 0.51
          && Math.abs(sep.y + sep.height + menu.rowGap - rows[1].y) < 0.51)
        probe.kv("separatorInset", line !== null && line.height === 1
          && line.x > 0
          && Math.abs(line.x - menu.separatorInset) < 0.51
          && Math.abs(line.width - (sep.width - 2 * menu.separatorInset)) < 0.51)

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
