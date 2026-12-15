pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.ytMusic

ShellRoot {
  YtMusicController { id: ctrl }

  Window {
    id: win

    width: 1000
    height: 330
    visible: true

    readonly property var cases: [
      { kind: "track", generic: true },
      { kind: "page", generic: true },
      { kind: "album" },
      { kind: "playlist" },
      { kind: "artist", banner: true },
      { kind: "artist", banner: false },
      { kind: "artist", banner: true, noListeners: true }
    ]
    property int caseIndex: 0
    property int samples: 0
    property bool loadingFixture: true
    property int viewportWidth: 1000

    Item {
      width: win.viewportWidth
      height: parent.height

      DetailPage { id: detail; anchors.fill: parent; controller: ctrl }
      PagePage { id: page; anchors.fill: parent; controller: ctrl }
    }

    function require(condition, message) {
      if (!condition)
        throw new Error("case " + win.caseIndex + " · " + message)
    }

    function close(actual, expected, message) {
      win.require(Math.abs(actual - expected) < 0.001,
        message + " (" + actual + " vs " + expected + ")")
    }

    function rect(item, host) {
      return item.mapToItem(host, Qt.rect(0, 0, item.width, item.height))
    }

    function findByObjectName(item, name) {
      if (item === null || item === undefined)
        return null
      if (String(item.objectName ?? "") === name && item.visible === true)
        return item
      const kids = item.children ?? []
      for (let i = 0; i < kids.length; i++) {
        const hit = win.findByObjectName(kids[i], name)
        if (hit !== null)
          return hit
      }
      return null
    }

    // Transform anchor (detail pages only): the buttons divider's
    // content-Y, or -1 when the surface has none (generic pages).
    function anchorAbsY(title, scroll) {
      const divider = win.findByObjectName(detail, "detailButtonsDivider")
      if (divider === null || divider.visible !== true)
        return -1
      return win.rect(divider, title).y + scroll
    }

    function fixture(test) {
      const item = { kind: test.kind, id: "fixture-" + win.caseIndex }
      const items = Array.from({ length: 24 }, (_, i) =>
        ({ kind: test.generic ? "track" : "album", id: "item-" + i, title: "Item " + i }))
      const info = test.kind === "artist" ? {
        description: "Artist bio",
        artworkUrl: test.banner ? "test-artwork" : "",
        monthlyListenersText: test.noListeners ? "" : "123,456 monthly listeners"
      } : {}
      const reply = {
        title: "Title " + win.caseIndex + " with a long name ".repeat(12),
        info: info,
        sections: [{items: items}]
      }
      detail.visible = !test.generic
      page.visible = !!test.generic
      if (test.generic) {
        ctrl.genericPageItem = item
        ctrl.genericPage = reply
      } else {
        ctrl.detailItem = item
        ctrl.detail = reply
      }
    }

    function sample(title, block, heading, listeners, bar, slot, scroll, expected) {
      title.flickable.contentY = scroll
      const from = win.rect(title.sourceSlot, title)
      const target = win.rect(slot, title)
      const actual = win.rect(block, title)
      win.close(title.progress, expected, "scroll progress at " + scroll)
      win.close(bar.opacity, expected, "bar opacity")
      win.require(bar.visible === (expected > 0), "bar visibility")
      win.close(bar.height, 52, "bar height")
      win.close(target.y + target.height / 2, 26, "bar slot center")
      win.close(actual.x, from.x + (target.x - from.x) * expected, "title x")
      const anchorAbs = win.anchorAbsY(title, scroll)
      const startY = anchorAbs >= 0
        ? Math.min(from.y + scroll,
            (from.y + scroll) - (anchorAbs - bar.height - from.height))
        : Math.min(from.y + scroll, target.y + 90)
      win.close(actual.y, expected === 0 ? from.y
        : startY + (target.y - startY) * expected, "title y")
      win.close(actual.width, from.width + (target.width - from.width) * expected, "title width")
      win.close(actual.height, from.height + (target.height - from.height) * expected, "title height")
      win.close(heading.font.pixelSize * heading.scale,
        title.titleSize + (17 - title.titleSize) * expected, "rendered font size")
      win.close(win.rect(heading, title).y, actual.y, "heading top")
      win.require(heading.parent === block && block.parent === title, "title host changed")
      if (listeners.visible) {
        const second = win.rect(listeners, title)
        win.close(second.y, actual.y + win.rect(heading, title).height + 2, "listener row gap")
        win.close(second.y + second.height, actual.y + actual.height, "listener row bottom")
      }
      if (expected === 1) {
        win.close(actual.x, target.x, "pinned left")
        win.close(actual.y, target.y, "pinned top")
        win.close(actual.width, target.width, "pinned width")
        win.close(actual.height, target.height, "pinned height")
        win.require(actual.y >= 0 && actual.y + actual.height <= bar.height, "clipped compact title")
      }
      win.samples++
    }

    function check(test, title) {
      const block = title.children.find(item => item.objectName === "stickyPageTitleBlock")
      const heading = block.children.find(item => item.objectName === "stickyPageHeading")
      const listeners = block.children.find(item => item.objectName === "stickyPageListeners")
      const bar = title.children.find(item => item.objectName === "stickyPageBar")
      const slot = bar.children.find(item => item.objectName === "stickyPageBarSlot")
      win.require(listeners.visible === (test.kind === "artist" && !test.noListeners), "artist rows")
      win.require(heading.font.pixelSize === (test.banner ? 56
        : test.generic ? 40 : Math.round(40 * detail.coverScale)),
        "expanded font size")
      const findAny = function(item, name) {
        if (item === null || item === undefined) return null
        if (String(item.objectName ?? "") === name) return item
        const kids = item.children ?? []
        for (let i = 0; i < kids.length; i++) {
          const hit = findAny(kids[i], name)
          if (hit !== null) return hit
        }
        return null
      }
      if (test.kind === "playlist") {
        ctrl.sidebarPlaylists = [{ kind: "playlist", id: "fixture-3" }]
        console.log("##KV## detail.savedFromWarmList="
          + (detail.librarySaved === true))
        const del = findAny(detail, "detailDeletePlaylistButton")
        console.log("##KV## delete.iconRed=" + (del !== null
          && del.iconColorKey === "red"))
        if (del !== null) {
          del.clicked()
          const armed = del.danger === true
            && String(del.label ?? "") === "Confirm delete"
          del.clicked()
          console.log("##KV## delete.twoStage=" + (armed
            && del.danger !== true))
        }
      }
      if (test.kind === "album") {
        const typeText = findAny(detail, "detailTypeText")
        const countsText = findAny(detail, "detailCountsText")
        const findWhere = function(item, pred) {
          if (item === null || item === undefined) return null
          if (pred(item)) return item
          const kids = item.children ?? []
          for (let i = 0; i < kids.length; i++) {
            const hit = findWhere(kids[i], pred)
            if (hit !== null) return hit
          }
          return null
        }
        const artistLine = findWhere(detail, it =>
          it.textScale !== undefined && it.track !== undefined)
        console.log("##KV## meta.sameSize=" + (typeText !== null
          && countsText !== null
          && typeText.font.pixelSize === countsText.font.pixelSize))
        console.log("##KV## meta.artistScaleMatches=" + (artistLine !== null
          && artistLine.textScale === detail.coverScale))
      }

      title.flickable.contentY = 0
      const flow = win.rect(title.sourceSlot, title)
      const anchor0 = win.anchorAbsY(title, 0)
      const startY0 = anchor0 >= 0
        ? Math.min(flow.y, flow.y - (anchor0 - bar.height - flow.height))
        : Math.min(flow.y, slot.y + 90)
      const start = Math.max(0, flow.y - startY0)
      const distance = Math.max(startY0 - slot.y, flow.height - slot.height)
      win.require(start + distance + 25 < title.flickable.contentHeight - title.flickable.height,
        "fixture must be scrollable through the pinned phase")
      const positions = [[0, 0], [start, 0], [start + distance / 4, 0.25],
        [start + distance / 2, 0.5], [start + distance * 0.999, 0.999],
        [start + distance, 1], [start + distance + 25, 1],
        [start + distance * 0.999, 0.999], [start + distance / 4, 0.25], [0, 0]]
      for (const [scroll, progress] of positions)
        win.sample(title, block, heading, listeners, bar, slot, scroll, progress)

      // Changing the viewport at fixed scroll must update the docked rect.
      title.flickable.contentY = start + distance + 25
      win.viewportWidth = 700
      win.close(slot.width, 652, "resized bar slot width")
      win.sample(title, block, heading, listeners, bar, slot, title.scrollY, 1)
      win.viewportWidth = 1000
      title.flickable.contentY = 0
    }

    FrameAnimation {
      id: frames

      running: true
      onTriggered: {
        try {
          const test = win.cases[win.caseIndex]
          if (win.loadingFixture) {
            win.fixture(test)
            win.loadingFixture = false
            return
          }
          const view = test.generic ? page : detail
          const title = view.children.find(item => item.objectName === "stickyPageTitle")
          if (title.flickable.contentHeight < 900)
            return
          win.check(test, title)
          win.caseIndex++
          win.loadingFixture = true
          if (win.caseIndex < win.cases.length)
            return
          console.log("##KV## samples=" + win.samples)
        } catch (error) {
          console.log("##ERROR## " + error)
        }
        frames.stop()
        console.log("##DONE##")
      }
    }
  }
}
