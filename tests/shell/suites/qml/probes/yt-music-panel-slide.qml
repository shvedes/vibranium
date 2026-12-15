pragma ComponentBehavior: Bound

import QtQuick
import qs.features.apps.ytMusic

// Panel-slide probe: toggling the queue panel must not reflow the
// page per animation frame. The page loader's width is counted
// across each toggle (open and close); the settled-footprint
// design (00-reactive-design) allows exactly one change per toggle
// — on the slide-finished edge when opening, on the slide-started
// edge when closing — while the panel itself slides by transform.
// A scripted 60-step drag then drives the same root drag actions
// the resizer's MouseArea calls: the panel surface follows live,
// but the QueuePanel content width and the page width must not
// change during the drag, and each changes exactly once on
// release.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }

  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var loader: null
  property var queuePanel: null
  property bool loaderConnected: false
  property bool counting: false
  property int widthChanges: 0
  property int contentWidthChanges: 0
  property int dragStep: 0
  property real dragStartX: 0
  property bool tipShown: false

  Component.onCompleted: {
    YtMusicApp.show()
    root.timer = Qt.createQmlObject(
      'import QtQuick; Timer { interval: 30; repeat: true; running: true }',
      root)
    root.timer.triggered.connect(root.tick)
  }

  function done(error) {
    kv("probe.error", error)
    timer.stop()
    console.log("##DONE##")
    Qt.quit()
  }

  function findAll(item, name, out) {
    if (item === null || item === undefined) return
    if (item.objectName === name) out.push(item)
    for (const child of item.children) root.findAll(child, name, out)
  }

  function findWhere(item, predicate, out) {
    if (item === null || item === undefined) return
    if (predicate(item)) out.push(item)
    for (const child of item.children) root.findWhere(child, predicate, out)
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    if (!c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return

    if (!root.loaderConnected) {
      root.loader = win.pageLoaderItem
      if (root.loader === null || root.loader === undefined) return
      root.loader.widthChanged.connect(function() {
        if (root.counting) root.widthChanges++
      })
      root.queuePanel = win.queuePanelItem
      if (root.queuePanel !== null && root.queuePanel !== undefined)
        root.queuePanel.widthChanged.connect(function() {
          if (root.counting) root.contentWidthChanges++
        })
      root.loaderConnected = true
    }

    if (root.phase === 0) {
      // Settled start: home loaded, panel closed, margins at rest.
      root.waitFrames++
      if (c.homeSections.length === 0 || root.waitFrames < 20) return
      kv("slide.initialShown", win.panelShown === true)
      kv("slide.initialMargin", win.panelLayoutRightMargin)
      const railBacks = []
      root.findAll(win.contentRoot, "railBackdrop", railBacks)
      kv("slide.railBackdrop", railBacks.length > 0)
      const panelBacks = []
      root.findAll(win.contentRoot, "panelBackdrop", panelBacks)
      kv("slide.panelBackdrop", panelBacks.length > 0)
      kv("slide.closedContentWidth", root.queuePanel !== null
        ? root.queuePanel.width : -1)
      kv("slide.closedOffset", Math.round(win.panelSlideOffset))
      kv("slide.closedPanelOpened", root.queuePanel !== null
        && root.queuePanel.panelOpened === true)
      const chevrons = []
      root.findAll(win.contentRoot, "panelPeekChevron", chevrons)
      kv("slide.chevronRestOpacity", chevrons.length > 0
        ? chevrons[0].opacity : -1)
      kv("slide.closedOpacity", root.queuePanel !== null
        ? root.queuePanel.opacity : -1)
      const strips = []
      root.findAll(win.contentRoot, "queueHideStrip", strips)
      kv("slide.hideStripWidth", strips.length > 0 ? strips[0].width : -1)
      const anchoredTips = []
      const tipHost = win.surface !== null && win.surface !== undefined
        ? win.surface.contentItem : win.contentRoot
      if (strips.length > 0)
        root.findWhere(tipHost,
          it => it.anchorItem === strips[0], anchoredTips)
      kv("slide.hideTipAnchored", anchoredTips.length > 0)
      const hoverAreas = []
      if (win.artworkOverlayItem !== null
          && win.artworkOverlayItem !== undefined)
        root.findWhere(win.artworkOverlayItem,
          it => it.hoverEnabled === true, hoverAreas)
      kv("slide.overlayBlocksHover", hoverAreas.length > 0)
      root.widthChanges = 0
      root.counting = true
      root.waitFrames = 0
      c.toggleQueuePanel()
      root.phase = 1
      return
    }
    if (root.phase === 1) {
      root.waitFrames++
      const landed = win.panelShown === true && win.panelSlideValue === 1
      if (!landed && root.waitFrames < 900) return
      if (!landed) { kv("slide.openLanded", false); root.phase = 99; return }
      // A few frames past the land edge so the one width change
      // has been delivered before counting stops.
      if (root.waitFrames < 900 && win.panelLayoutRightMargin
          !== win.panelTargetWidth) return
      root.waitFrames++
      if (root.waitFrames < (root.tipShown ? 60 : 12)) return
      root.counting = false
      kv("slide.openPanelOpened", root.queuePanel !== null
        && root.queuePanel.panelOpened === true)
      const tipHost2 = win.surface !== null && win.surface !== undefined
        ? win.surface.contentItem : win.contentRoot
      const tips2 = []
      const strips2 = []
      root.findAll(win.contentRoot, "queueHideStrip", strips2)
      if (strips2.length > 0)
        root.findWhere(tipHost2, it => it.anchorItem === strips2[0], tips2)
      // Placement is consumed only while shown (the tooltip watches
      // ancestor transforms only then, by design): show it on the
      // settled strip, let the show edge re-place, then compare.
      if (tips2.length > 0 && !root.tipShown) {
        root.tipShown = true
        tips2[0].open = true
        root.waitFrames = 0
        return
      }
      kv("slide.hideTipAnchoredPos", tips2.length > 0
        && Math.abs(tips2[0].anchorPoint.x
          - strips2[0].mapToItem(tipHost2, 0, 0).x) < 0.5)
      kv("slide.openWidthChanges", root.widthChanges)
      kv("slide.openMargin", win.panelLayoutRightMargin)
      kv("slide.openTargetMargin", win.panelTargetWidth)
      root.widthChanges = 0
      root.counting = true
      root.waitFrames = 0
      c.toggleQueuePanel()
      root.phase = 2
      return
    }
    if (root.phase === 2) {
      root.waitFrames++
      const closed = win.panelShown !== true && win.panelSlideValue === 0
      if (!closed && root.waitFrames < 900) return
      if (!closed) { kv("slide.closeLanded", false); root.phase = 99; return }
      if (root.waitFrames < 900 && win.panelLayoutRightMargin !== 28)
        return
      root.waitFrames++
      if (root.waitFrames < 12) return
      root.counting = false
      kv("slide.closeWidthChanges", root.widthChanges)
      kv("slide.closeMargin", win.panelLayoutRightMargin)
      kv("slide.closeSlide", win.panelSlideValue)
      // Reopen settled, then script the drag-resize.
      root.waitFrames = 0
      c.toggleQueuePanel()
      root.phase = 25
      return
    }
    if (root.phase === 25) {
      root.waitFrames++
      const landed = win.panelShown === true && win.panelSlideValue === 1
        && win.panelLayoutRightMargin === win.panelTargetWidth
      if (!landed && root.waitFrames < 900) return
      if (!landed) { kv("drag.reopenLanded", false); root.phase = 99; return }
      root.waitFrames++
      if (root.waitFrames < 12) return
      kv("drag.startSurfaceWidth", win.rightPanelItem.width)
      kv("drag.startContentWidth", root.queuePanel !== null
        ? root.queuePanel.width : -1)
      root.widthChanges = 0
      root.contentWidthChanges = 0
      root.counting = true
      root.dragStep = 0
      root.dragStartX = win.rightPanelItem.x + win.panelSlideOffset
      win._panelDragPressed(root.dragStartX)
      root.waitFrames = 0
      root.phase = 3
      return
    }
    if (root.phase === 3) {
      root.dragStep++
      win._panelDragMoved(root.dragStartX - root.dragStep)
      if (root.dragStep < 60) return
      root.waitFrames = 0
      root.phase = 31
      return
    }
    if (root.phase === 31) {
      root.waitFrames++
      if (root.waitFrames < 5) return
      kv("drag.contentDuring", root.contentWidthChanges)
      kv("drag.pageDuring", root.widthChanges)
      kv("drag.surfaceWidthDuring", win.rightPanelItem.width)
      kv("drag.contentWidthDuring", root.queuePanel !== null
        ? root.queuePanel.width : -1)
      win._panelDragReleased()
      root.waitFrames = 0
      root.phase = 4
      return
    }
    if (root.phase === 4) {
      root.waitFrames++
      const committed = win.panelWidth === 420
        && win.panelLayoutRightMargin === 420
        && root.queuePanel !== null && root.queuePanel.width === 420
      if (!committed && root.waitFrames < 900) return
      if (!committed) { kv("drag.committed", false); root.phase = 99; return }
      root.waitFrames++
      if (root.waitFrames < 12) return
      root.counting = false
      kv("drag.contentAfterRelease", root.contentWidthChanges)
      kv("drag.pageAfterRelease", root.widthChanges)
      kv("drag.finalPanelWidth", win.panelWidth)
      kv("drag.finalMargin", win.panelLayoutRightMargin)
      done("")
      return
    }
    if (root.phase === 99) done("")
  }
}
