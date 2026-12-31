// Probe: shared ContextMenu layout, clamping, disabled/separator guards and
// activation. The placement arithmetic is covered by the JS suite; this drives
// the real QML card and its row contract in an event loop.
import QtQuick
import qs.common
import Vibranium.Common.Ui 1.0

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

  // Every live ToolTip under an item (tips reparent to the window
  // surface, so walk from the probe root, not from the menu).
  function findTips(item, out) {
    if (item === null || item === undefined) return out
    if (item.suppressed !== undefined && item.anchorItem !== null
      && item.anchorItem !== undefined) out.push(item)
    const kids = item.children || []
    for (let i = 0; i < kids.length; i++) probe.findTips(kids[i], out)
    return out
  }

  ContextMenu {
    id: menu

    boundWidth: probe.width
    boundHeight: probe.height
    entries: [
      { label: "Enabled", icon: "copy", payload: 1 },
      { separator: true, payload: 2 },
      { label: "Disabled", icon: "remove", enabled: false, disabledTip: "Not available here", payload: 3 }
    ]
    onActivated: entry => probe.activated = Number(entry.payload)
  }

  // Sizing/anchoring scenarios: a menu anchored near the bottom-right must
  // hang off its anchor (never pin to the top-left), widen past its floor
  // to fit its widest entry, and yield only to the bounds.
  ContextMenu {
    id: wideMenu

    // Wider than the probe surface itself: this scenario measures the
    // content-fitted width, so its bounds must leave the entry room.
    boundWidth: 900
    boundHeight: 700
    minWidth: 180
    entries: [
      { label: "A very long menu entry label that must fit in full", payload: 1 },
      { label: "Short", payload: 2 }
    ]
  }

  ContextMenu {
    id: hugeMenu

    boundWidth: probe.width
    boundHeight: probe.height
    entries: [
      { label: "An entry label far wider than the whole probe surface can hold even once", payload: 1 }
    ]
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    menu.openAt(-20, 500)
  }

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
        probe.kv("naturalWidthFitsContent", menu.width
          >= menu.contentWidth + 2 * menu.padding - 0.5)

        probe.kv("enabled", menu.activate(menu.entries[0]))
        probe.kv("activated", probe.activated)
        probe.kv("closed", menu.open)

        // Anchored near the bottom-right corner: flips above the anchor
        // and centres on it, clamped inside the bounds.
        wideMenu.openFor({ x: 300, y: 650, width: 40, height: 20 })
        probe.kv("wideX", wideMenu.x)
        probe.kv("wideY", wideMenu.y)
        probe.kv("wideW", wideMenu.width)
        probe.kv("wideContent", wideMenu.contentWidth)
        probe.kv("wideAboveAnchor", wideMenu.y + wideMenu.height <= 650 - wideMenu.gap + 0.5)
        probe.kv("wideNearAnchor", wideMenu.x > 60 && wideMenu.y > 100)
        probe.kv("wideNotTopLeft", !(wideMenu.x <= wideMenu.edge && wideMenu.y <= wideMenu.edge))
        probe.kv("wideInside", wideMenu.x >= wideMenu.edge
          && wideMenu.y >= wideMenu.edge
          && wideMenu.x + wideMenu.width <= wideMenu.boundWidth - wideMenu.edge + 0.5
          && wideMenu.y + wideMenu.height <= wideMenu.boundHeight - wideMenu.edge + 0.5)
        probe.kv("wideAtLeastFloor", wideMenu.width >= wideMenu.minWidth)
        probe.kv("wideFitsWidestEntry", wideMenu.width
          >= wideMenu.contentWidth + 2 * wideMenu.padding - 0.5)
        wideMenu.close()

        // An entry wider than the bounds: the card yields to the bounds
        // and stays wholly inside them.
        hugeMenu.openFor({ x: 300, y: 100, width: 40, height: 20 })
        probe.kv("hugeClampedInside", hugeMenu.x >= hugeMenu.edge
          && hugeMenu.y >= hugeMenu.edge
          && hugeMenu.x + hugeMenu.width <= probe.width - hugeMenu.edge + 0.5
          && hugeMenu.width <= probe.width - 2 * hugeMenu.edge + 0.5)
        hugeMenu.close()

        // Fractional bounds (non-integer scale factors): the clamp
        // stays inside the fractional edge within rounding tolerance.
        hugeMenu.boundWidth = probe.width + 0.5
        hugeMenu.openFor({ x: 300, y: 100, width: 40, height: 20 })
        probe.kv("fractionalClampedInside", hugeMenu.x >= hugeMenu.edge - 0.001
          && hugeMenu.x + hugeMenu.width <= hugeMenu.boundWidth - hugeMenu.edge + 0.5
          && hugeMenu.width <= hugeMenu.boundWidth - 2 * hugeMenu.edge + 0.5)
        hugeMenu.close()
        hugeMenu.boundWidth = probe.width

        // A disabled row's explanation tip is part of the open menu: the
        // menu being open must not suppress it (its ToolTip carries no
        // suppression while the card is showing).
        menu.openAt(10, 10)
        let rowTip = null
        const surfaceWin = probe.Window.window
        const surface = surfaceWin !== null && surfaceWin !== undefined
          ? surfaceWin.contentItem : probe
        const probeRowTips = probe.findTips(surface !== null ? surface : probe, [])
        for (let i = 0; i < probeRowTips.length; i++) {
          if (String(probeRowTips[i].text ?? "") === "Not available here")
            rowTip = probeRowTips[i]
        }
        probe.kv("disabledRowTipPresent", rowTip !== null)
        probe.kv("disabledRowTipNotSuppressed", rowTip !== null && rowTip.suppressed === false)
        menu.close()
        menu.openAt(-20, 500)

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
