// Probe: recursive cascades, right-pinned chevrons, 100ms hover, activation
// propagation and content-sized cards in the shared ContextMenu.
import QtQuick
import QtTest
import qs.common
import Vibranium.Common.Ui 1.0

Window {
  id: probe

  width: 600
  height: 400
  visible: true

  property int activated: 0
  property var lastPayload: null
  property double hoverStarted: 0
  property double hoverElapsed: 0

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

  function rows(menu) {
    return probe.findAll(menu, "contextMenuRow", [])
      .filter(row => row.modelData && row.modelData.separator !== true)
  }

  QtObject {
    id: childAction
    readonly property string label: "Child"
    readonly property int payload: 3
    property bool enabled: false
  }

  ContextMenu {
    id: menu

    boundWidth: probe.width
    boundHeight: probe.height
    entries: [
      { label: "X", payload: 1 },
      { label: "A much longer parent entry", payload: 2, cascade: [
        childAction,
        { label: "Another much longer child", payload: 4, cascade: [
          { label: "Grandchild", payload: 5 }
        ] }
      ] },
      { label: "Remote chevron", hasChildren: true, payload: 6 }
    ]
    on_CascadeOpenChanged: if (_cascadeOpen) probe.hoverElapsed = Date.now() - probe.hoverStarted
    onActivated: entry => {
      probe.activated++
      probe.lastPayload = entry.payload
    }
  }

  ContextMenu {
    id: shortMenu

    boundWidth: 300
    boundHeight: 300
    // No floor width: with the narrow fallback font the runner's
    // private HOME resolves, the long label's fitted width lands
    // under the default 190 floor and both menus read equal.
    minWidth: 0
    entries: [ { label: "X" } ]
  }

  ContextMenu {
    id: longMenu

    boundWidth: 300
    boundHeight: 300
    minWidth: 0
    entries: [ { label: "A very long entry label" }, { label: "X" } ]
  }

  // Opens against the right edge, so its cascade must flip to the left. Moving
  // the same open menu to the left edge must flip the chevron back without a
  // second placement calculation or a timer.
  ContextMenu {
    id: edgeMenu

    boundWidth: probe.width
    boundHeight: probe.height
    entries: [
      { label: "Edge parent", payload: 20, cascade: [
        { label: "Edge child", payload: 21, cascade: [
          { label: "Edge grandchild", payload: 22 }
        ] }
      ] }
    ]
  }

  Component.onCompleted: {
    probe.kv("probe.error", "")
    menu.openAt(20, 20)
    shortMenu.openAt(20, 200)
    longMenu.openAt(150, 200)
    edgeMenu.openAt(probe.width - 10, 60)
    MotionPolicy.debugForceOn = true
  }

  TestCase {
    id: pointer
    when: false
  }

  // The width reads below need settled text metrics: on a cold
  // fontconfig cache (the runner's private HOME) the first glyph
  // measurements come back zero well past 180 ms, and both sizing
  // menus read at their floor width.
  Timer {
    interval: 900
    running: true
    onTriggered: probe.checkMenus()
  }

  function checkMenus() {
    try {
      const allRows = probe.rows(menu)
      const parent = allRows.find(row => row.modelData.payload === 2) ?? null
      const plain = allRows.find(row => row.modelData.payload === 1) ?? null
      const remote = allRows.find(row => row.modelData.payload === 6) ?? null
      probe.kv("chevron", parent !== null
        && probe.findAll(parent, "contextMenuChevron", []).some(chevron => chevron.visible))
      probe.kv("remoteChevron", remote !== null
        && probe.findAll(remote, "contextMenuChevron", []).some(chevron => chevron.visible))
      probe.kv("plainNoChevron", plain !== null
        && !probe.findAll(plain, "contextMenuChevron", []).some(chevron => chevron.visible))
      probe.kv("hasCascade", parent !== null && parent.hasCascade === true)

      let chevronRight = false
      let chevronInsideContent = false
      if (parent !== null) {
        const chevron = probe.findAll(parent, "contextMenuChevron", [])[0] ?? null
        if (chevron !== null && chevron.parent !== null) {
          chevronRight = Math.abs(chevron.x + chevron.width - chevron.parent.width) < 0.51
          chevronInsideContent = chevron.parent.anchors.right !== undefined
          const renderedRight = chevron.parent.x + chevron.x + chevron.width
          chevronInsideContent = renderedRight <= parent.width - menu.rowPadding + 0.51
            && renderedRight >= parent.width - menu.rowPadding - 0.51
        }
      }
      probe.kv("chevronRight", chevronRight)
      probe.kv("chevronRenderedRight", chevronInsideContent)

      probe.kv("hoverMs", menu.cascadeHoverMs)
      probe.kv("cascadeOpenBefore", menu._cascadeOpen)

      // Sizing is independent of any hardcoded card width. Height follows the
      // number of entries; width follows the widest rendered row.
      probe.kv("shortWidth", shortMenu.width)
      probe.kv("longWidth", longMenu.width)
      probe.kv("shortHeight", shortMenu.height)
      probe.kv("longHeight", longMenu.height)
      probe.kv("widestRowsFit", probe.rows(longMenu).every(row => {
        const flick = probe.findAll(longMenu, "contextMenuFlick", [])[0] ?? null
        return flick !== null && row.width <= flick.width + 0.001
      }))

      pointer.mouseMove(probe.contentItem, 500, 300)
      probe.hoverStarted = Date.now()
      pointer.mouseMove(parent)
      probe.kv("cascadePending", menu._cascadePendingRow === parent && !menu._cascadeOpen)
      pointer.tryVerify(() => menu._cascadeOpen, 1800)
      probe.kv("cascadeWaited", probe.hoverElapsed >= 75)

      const nestedRows = probe.rows(menu)
      const child = nestedRows.find(row => row.modelData.payload === 3)
      const grandParent = nestedRows.find(row => row.modelData.payload === 4)
      const childCard = probe.findAll(menu, "contextMenuCard", [])
        .find(card => probe.findAll(card, "contextMenuRow", []).includes(child))
      const innerMenu = childCard?.parent
      pointer.tryVerify(() => innerMenu?.visible && innerMenu.opacity >= 0.99, 1800)
      probe.kv("childRendered", child.visible && innerMenu.opacity >= 0.99)
      probe.kv("cascadeRowsAligned", Math.abs(
        child.mapToItem(probe.contentItem, 0, 0).y
        - parent.mapToItem(probe.contentItem, 0, 0).y) < 1.5)
      probe.kv("childMinWidth", innerMenu.width >= 190)
      const childX = innerMenu.mapToItem(probe.contentItem, 0, 0).x
      probe.kv("cardsSeparated", childX >= menu.x + menu.width + menu.gap)
      probe.kv("recursiveChevron", grandParent?.hasCascade === true)

      const disabled = child.rowEnabled === false
      pointer.mouseMove(child)
      childAction.enabled = true
      pointer.wait(200)
      probe.kv("hoverOverChild", menu._cascadeOpen && innerMenu.pointerInside)

      const parentFill = probe.findAll(parent, "contextMenuRowFill", [])[0] ?? null
      probe.kv("parentFillWhileInChild", parentFill !== null
        && parentFill.opacity === 1)
      probe.kv("updatedLeafInPlace", disabled && child.rowEnabled
        && probe.rows(menu).find(row => row.modelData.payload === 3) === child)

      pointer.mouseClick(child)
      probe.kv("activatedCount", probe.activated)
      probe.kv("activatedPayload", probe.lastPayload)
      probe.kv("rootOpenAfterActivation", menu.open)
      probe.kv("cascadeOpenAfterActivation", menu._cascadeOpen)

      // The chevron follows the resolved cascade side at every level.
      const edgeRow = probe.rows(edgeMenu).find(row => row.modelData.payload === 20)
      pointer.mouseMove(edgeRow)
      pointer.tryVerify(() => edgeMenu._cascadeOpen, 1400)
      const edgeChevron = probe.findAll(edgeRow, "contextMenuChevron", [])[0] ?? null
      probe.kv("edgeCascadeSide", String(edgeMenu._cascadeRenderedPlace.side))
      probe.kv("edgeChevronFlipped", edgeMenu._cascadeRenderedPlace.side === "left"
        && edgeChevron !== null && String(edgeChevron.text) === "‹")
      const nestedRow = probe.rows(edgeMenu).find(row => row.modelData.payload === 21)
      const nestedCard = probe.findAll(edgeMenu, "contextMenuCard", [])
        .find(card => probe.findAll(card, "contextMenuRow", []).includes(nestedRow))
      const nestedMenu = nestedCard?.parent
      pointer.mouseMove(nestedRow)
      pointer.tryVerify(() => nestedMenu?._cascadeOpen, 1400)
      const nestedChevron = probe.findAll(nestedRow, "contextMenuChevron", [])[0] ?? null
      probe.kv("nestedCascadeSide", String(nestedMenu?._cascadeRenderedPlace.side ?? ""))
      probe.kv("nestedChevronMatches", nestedChevron !== null
        && String(nestedChevron.text)
          === (nestedMenu?._cascadeRenderedPlace.side === "left" ? "‹" : "›"))
      edgeMenu.openAt(30, 60)
      pointer.tryVerify(() => edgeMenu._cascadeRenderedPlace.side === "right", 1400)
      const restoredChevron = probe.findAll(edgeRow, "contextMenuChevron", [])[0] ?? null
      probe.kv("edgeChevronRestored", edgeMenu._cascadeRenderedPlace.side === "right"
        && restoredChevron !== null && String(restoredChevron.text) === "›")
    } catch (e) {
      probe.kv("probe.error", "" + (e && e.message ? e.message : e))
    }
    console.log("##DONE##")
  }
}
