// Probe: the shared Dropdown sizes its panel from its entries (never
// narrower than its trigger, wide enough for the widest entry, clamped
// by the surface), follows entry changes while expanded, and suppresses
// its trigger's tooltip while expanded — through dismissal, rapid
// reopen, delayed reveal re-arming, and destruction of a suppressed
// tip's anchor.
import QtQuick
import qs.common
import Vibranium.Common.Ui 1.0

Item {
  id: probe

  width: 800
  height: 600
  property int step: 0
  property int ticks: 0
  property real widthWhenOpen: 0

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

  function findNamed(item, name) {
    const found = probe.findAll(item, name, [])
    return found.length > 0 ? found[0] : null
  }

  // Tips reparent to the window surface, which sits above this probe
  // root, so anchor-subtree walks cannot reach them.
  function findTip2() {
    const surfaceWin = probe.Window.window
    const surface = surfaceWin !== null && surfaceWin !== undefined
      ? surfaceWin.contentItem : null
    const fromSurface = surface !== null ? probe.findNamed(surface, "sizingTip2") : null
    return fromSurface !== null ? fromSurface : probe.findNamed(probe, "sizingTip2")
  }

  Rectangle {
    id: trigger

    objectName: "sizingTrigger"
    x: 80
    y: 80
    width: 120
    height: 36
    color: "transparent"
  }

  // Zero-delay tip: shows and hides with the suppression state itself.
  ToolTip {
    id: tip

    objectName: "sizingTip"
    anchorItem: trigger
    text: "Trigger hint"
    open: false
    suppressed: drop.open
    delay: 0
    side: "bottom"
  }

  // Delayed tip: dismissal must re-arm the normal hover delay instead
  // of flashing the bubble straight back on.
  ToolTip {
    id: tipDelay

    objectName: "sizingTipDelay"
    anchorItem: trigger
    text: "Delayed hint"
    open: false
    suppressed: drop.open
    delay: 300
    side: "bottom"
  }

  // A second anchor whose whole subtree is destroyed while its tip is
  // suppressed and the dropdown is expanded.
  Loader {
    id: anchorLoader

    objectName: "sizingAnchorLoader"
    active: false
    sourceComponent: Component {
      Rectangle {
        id: anchor2

        objectName: "sizingAnchor2"
        x: 320
        y: 80
        width: 80
        height: 36
        color: "transparent"

        ToolTip {
          objectName: "sizingTip2"
          anchorItem: anchor2
          text: "Second hint"
          open: false
          suppressed: drop.open
          delay: 0
          side: "bottom"
        }
      }
    }
  }

  Dropdown {
    id: drop

    anchors.fill: parent
    entries: [
      { id: "a", label: "Short", icon: "file" },
      { id: "b", label: "A very long dropdown entry label with detail", icon: "image" },
      { id: "c", label: "Medium entry", icon: "file-folder", detail: "detail text" }
    ]
    currentId: "a"
    title: "Sizing"
  }

  Timer {
    interval: 100
    running: true
    repeat: true

    onTriggered: {
      try {
        if (++probe.ticks > 200) {
          probe.kv("probe.error", "timeout at step " + probe.step)
          console.log("##DONE##")
          stop()
          return
        }
        switch (probe.step) {
        case 0:
          tip.open = true
          tipDelay.open = true
          probe.step = 1
          return
        case 1:
          probe.kv("tipVisibleBefore", tip.visible && tip.opacity > 0.5)
          probe.kv("delayedTipPending", !tipDelay.visible)
          drop.show(trigger)
          probe.step = 2
          return
        case 2: {
          if (!drop.open) return
          probe.kv("tipHiddenWhileOpen", !tip.visible || tip.opacity < 0.05)
          probe.kv("delayedTipHiddenWhileOpen", !tipDelay.visible || tipDelay.opacity < 0.05)
          const panel = probe.findNamed(probe, "dropdownPanel")
          probe.kv("panelFound", panel !== null)
          probe.kv("panelAtLeastTrigger", panel !== null && panel.width >= trigger.width)
          probe.kv("panelInsideSurface", panel !== null && panel.x >= 0
            && panel.x + panel.width <= probe.width + 0.5)
          let longIntact = false
          const labels = probe.findAll(probe, "dropdownEntryLabel", [])
          for (let i = 0; i < labels.length; i++) {
            if (String(labels[i].text).startsWith("A very long")
              && labels[i].truncated === false) longIntact = true
          }
          probe.kv("longEntryNotTruncated", longIntact)
          probe.kv("panelWiderThanTrigger", panel !== null && panel.width > trigger.width + 40)
          probe.widthWhenOpen = panel !== null ? panel.width : 0
          // Dynamic content while expanded: the panel follows.
          drop.entries = [
            { id: "a", label: "Short", icon: "file" },
            { id: "b", label: "An even longer replacement entry label while the list is open with more text", icon: "image" }
          ]
          probe.step = 3
          return
        }
        case 3: {
          const panel = probe.findNamed(probe, "dropdownPanel")
          if (panel === null || panel.width <= probe.widthWhenOpen) return
          probe.kv("panelWidensWhileOpen", true)
          probe.step = 4
          return
        }
        case 4:
          // Rapid reopen: close and show again in the same turn. No
          // stale suppression latch, no tip flash between the two.
          drop.close()
          drop.show(trigger)
          probe.step = 5
          return
        case 5:
          if (!drop.open) return
          probe.kv("tipHiddenAfterRapidReopen", !tip.visible || tip.opacity < 0.05)
          drop.close()
          probe.step = 6
          return
        case 6:
          if (drop.open) return
          probe.kv("tipReturnsAfterClose", tip.visible && tip.opacity > 0.5)
          probe.kv("delayedTipNoFlash", !tipDelay.visible)
          probe.step = 7
          return
        case 7:
          if (!tipDelay.visible) return
          probe.kv("delayedTipReturns", tipDelay.opacity > 0.5)
          anchorLoader.active = true
          probe.step = 8
          return
        case 8: {
          const tip2 = probe.findTip2()
          if (tip2 === null) return
          if (!tip2.open) { tip2.open = true; return }
          if (!(tip2.visible && tip2.opacity > 0.5)) return
          probe.kv("secondTipVisible", true)
          drop.show(trigger)
          probe.step = 9
          return
        }
        case 9: {
          const tip2 = probe.findTip2()
          probe.kv("secondTipHiddenWhileOpen", tip2 !== null
            && (!tip2.visible || tip2.opacity < 0.05))
          // Destroy the anchor (and its tip) while suppressed + expanded.
          anchorLoader.active = false
          probe.step = 10
          return
        }
        case 10:
          probe.kv("anchorDestroyedNoError", probe.findTip2() === null)
          drop.close()
          probe.step = 11
          return
        case 11:
          if (drop.open) return
          probe.kv("tipReturnsFinal", tip.visible && tip.opacity > 0.5)
          console.log("##DONE##")
          stop()
          return
        }
      } catch (e) {
        probe.kv("probe.error", "" + (e && e.message ? e.message : e))
        console.log("##DONE##")
        stop()
      }
    }
  }
  Component.onCompleted: probe.kv("probe.error", "")
}
