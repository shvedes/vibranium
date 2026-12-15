pragma ComponentBehavior: Bound

import QtQuick
import qs.features.apps.ytMusic

// Home pagination probe: the fake backend serves home in pages
// (plain shelves, then chip-scoped pages). Covers append-only
// growth with delegate identity + scroll preserved, a chip switch
// retiring an in-flight page, a failed page with footer retry,
// and a libraryChanged "home" reload from page 1.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }

  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var capturedDelegates: []
  property bool capturedP1: false
  property bool sawChillOnly: false
  property bool sawQuickAfterChill: false
  property bool sawReloadP1: false
  property bool reloadArmed: false
  property bool chillTapped: false
  property bool sawSectionsKeptDuringFade: false
  property bool sawSkeletonDuringSwitch: false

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

  function titlesOf(c) {
    return c.homeSections.map(function(s) { return String(s.title ?? "") })
      .join("|")
  }

  function pageItem(win) {
    const loader = win.pageLoaderItem
    return loader !== null && loader !== undefined ? loader.item : null
  }

  function sectionDelegates(win) {
    const page = root.pageItem(win)
    const out = []
    if (page !== null && page !== undefined)
      root.findAll(page, "homeSection", out)
    return out
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    if (!c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return
    const titles = root.titlesOf(c)

    // Recorders (state that may only exist for a few frames).
    if (root.phase >= 1 && !root.capturedP1 && !c.homeLoading
        && titles === "Home shelf|Listen again") {
      root.capturedP1 = true
      root.capturedDelegates = root.sectionDelegates(win)
      const page = root.pageItem(win)
      if (page !== null && page !== undefined && page.flickItem)
        page.flickItem.contentY = 50
      kv("home.p1Captured", root.capturedDelegates.length)
    }
    if (root.phase >= 12) {
      if (titles === "Chill shelf") root.sawChillOnly = true
      if (titles.indexOf("Quick picks") >= 0) root.sawQuickAfterChill = true
    }
    if (root.chillTapped && titles === "Home shelf|Listen again")
      root.sawSectionsKeptDuringFade = true
    if (root.chillTapped && c.homeLoading && c.homeSections.length === 0) {
      const sk = root.pageItem(win)?.skeletonItem
      if (sk !== null && sk !== undefined && sk.visible === true
          && sk.opacity > 0.5)
        root.sawSkeletonDuringSwitch = true
    }
    if (root.reloadArmed && titles === "Chill shelf")
      root.sawReloadP1 = true

    if (root.phase === 0) {
      c.setPage("home")
      c._call("fakeSetBrowseDelay", { value: 250 }, function() { }, null)
      root.phase = 1
      return
    }

    if (root.phase === 1) {
      root.waitFrames++
      const allPlain = titles
        === "Home shelf|Listen again|Quick picks|Forgotten favorites"
      if (!allPlain && root.waitFrames < 900) return
      const delegates = root.sectionDelegates(win)
      const page = root.pageItem(win)
      let identity = delegates.length === 4
        && root.capturedDelegates.length === 2
      for (let i = 0; identity && i < root.capturedDelegates.length; i++)
        identity = delegates[i] === root.capturedDelegates[i]
      kv("home.plainTitles", titles)
      kv("home.identityKept", identity)
      kv("home.scrollYAfterAppend", page !== null && page !== undefined
        && page.flickItem ? Math.round(page.flickItem.contentY) : -1)
      kv("home.plainContinuation", c.homeContinuation)
      if (!allPlain || !identity) { root.phase = 99; return }
      // Chip switch mid-pagination: slow the backend, reload
      // plain page 1, start its page 2, then tap Chill.
      c._call("fakeSetBrowseDelay", { value: 400 }, function() {
        c.tapHomeChip({ selected: false, params: "", deselectParams: "" })
        root.waitFrames = 0
        root.phase = 11
      }, function() { done("delay failed") })
      return
    }

    if (root.phase === 11) {
      root.waitFrames++
      const p1 = titles === "Home shelf|Listen again" && !c.homeLoading
      if (!p1 && root.waitFrames < 900) return
      if (!p1) { kv("chip.p1Relanded", false); root.phase = 99; return }
      kv("chip.p1Relanded", true)
      c.loadMoreHome()
      const chips = Array.isArray(c.homeInfo.chips) ? c.homeInfo.chips : []
      const chill = chips.find(function(ch) {
        return String(ch.params ?? "") === "chipchill"
      })
      if (chill === undefined) { done("no chill chip"); return }
      c.tapHomeChip(chill)
      root.chillTapped = true
      c._call("fakeHomeFailOnce", { }, function() { root.phase = 12 },
        function() { done("arm fail failed") })
      root.waitFrames = 0
      return
    }

    if (root.phase === 12) {
      root.waitFrames++
      if (!c.homePageFailed && root.waitFrames < 900) return
      kv("fail.footerFailed", c.homePageFailed === true)
      kv("fail.sections", titles)
      kv("chip.sawChillOnly", root.sawChillOnly)
      kv("chip.sawQuickAfterChill", root.sawQuickAfterChill)
      kv("chip.sectionsKeptDuringFade", root.sawSectionsKeptDuringFade)
      kv("chip.sawSkeletonDuringSwitch", root.sawSkeletonDuringSwitch)
      if (!c.homePageFailed) { root.phase = 99; return }
      c._call("fakeSetBrowseDelay", { value: 0 }, function() {
        const page = root.pageItem(win)
        const buttons = []
        if (page !== null && page !== undefined)
          root.findAll(page, "homeRetryButton", buttons)
        const btn = buttons.find(function(b) { return b.visible === true })
        kv("fail.retryVisible", btn !== undefined)
        if (btn !== undefined) btn.clicked()
        root.waitFrames = 0
        root.phase = 13
      }, function() { done("delay clear failed") })
      return
    }

    if (root.phase === 13) {
      root.waitFrames++
      const both = titles === "Chill shelf|Chill more"
        && c.homeContinuation === ""
      if (!both && root.waitFrames < 900) return
      kv("retry.titles", titles)
      if (!both) { root.phase = 99; return }
      // libraryChanged "home": reload from page 1 (slow enough
      // to observe the reset, then let page 2 land again).
      root.reloadArmed = true
      c._call("fakeSetBrowseDelay", { value: 250 }, function() {
        c._onLibraryChanged({ scopes: ["home"] })
        root.waitFrames = 0
        root.phase = 14
      }, function() { done("delay set failed") })
      return
    }

    if (root.phase === 14) {
      root.waitFrames++
      if (root.sawReloadP1 && root.waitFrames >= 2) {
        c._call("fakeSetBrowseDelay", { value: 0 }, function() { }, null)
        root.reloadArmed = false
        root.waitFrames = 0
        root.phase = 15
        return
      }
      if (root.waitFrames >= 900) root.phase = 99
      return
    }

    if (root.phase === 15) {
      root.waitFrames++
      const both = titles === "Chill shelf|Chill more"
        && c.homeContinuation === ""
      if (!both && root.waitFrames < 900) return
      kv("reload.sawP1", root.sawReloadP1)
      kv("reload.finalTitles", titles)
      done("")
      return
    }

    if (root.phase === 99) done("")
  }
}
