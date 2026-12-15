pragma ComponentBehavior: Bound

import QtQuick
import qs.features.apps.ytMusic

// In-place account updates + episode rows probe:
//   - Not interested on a mid-page home tile: the tile collapses
//     in place, scrollY and every other delegate instance are
//     kept, and no home browse happens for the own write; Undo
//     un-hides it the same way. Hide artist behaves likewise.
//   - Owned playlist: remove hides by setVideoId (trackCount--)
//     and add-suggestion appends with the reply's setVideoId
//     (trackCount++), both keeping scrollY with no re-browse.
//   - Episode rows (podcast page vs search): line 2 date/show,
//     line 3 progress+remaining / Played / description, one
//     height for every episode row, no artist-line repeat.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }
  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var menuObj: null
  property var capturedCards: ({})
  property var targetCard: null
  property int browseBefore: -1
  property int scrollBefore: -1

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

  function collectTexts(item, out) {
    if (item === null || item === undefined) return
    if (item.text !== undefined && item.font !== null
        && item.font !== undefined) out.push(item)
    for (const child of item.children) root.collectTexts(child, out)
  }

  function named(item, name) {
    const hits = []
    root.findAll(item, name, hits)
    return hits.length > 0 ? hits[0] : null
  }

  function pageItem(win) {
    const loader = win.pageLoaderItem
    return loader !== null && loader !== undefined ? loader.item : null
  }

  function menuRoot() {
    if (root.menuObj === null || root.menuObj === undefined) {
      const win = YtMusicApp.contentView
      const menu = root.named(win.contentRoot, "ytMusicItemMenu")
      root.menuObj = menu !== null ? menu.parent : null
    }
    return root.menuObj
  }

  function menuEntriesFor(c, item, siblings) {
    const win = YtMusicApp.contentView
    c.itemMenuRequested(item, siblings, win.pageLoaderItem, 10, 10)
    const menu = root.named(win.contentRoot, "ytMusicItemMenu")
    return menu !== null ? (menu.entries ?? []) : []
  }

  function visibleTitles(c, tracks) {
    return (tracks ?? []).filter(t => !c.isItemHidden(t))
      .map(t => String(t.title ?? "")).join("|")
  }

  function cardMap(page) {
    const map = ({})
    const walk = function(item) {
      if (item.cardWidth !== undefined && item.item !== undefined
          && item.item !== null && String(item.item.id ?? "") !== "")
        map[String(item.item.kind ?? "") + ":" + String(item.item.id)] = item
      for (const child of item.children) walk(child)
    }
    if (page !== null && page !== undefined) walk(page)
    return map
  }

  function identityKept(before, after, exceptKey) {
    let kept = true
    let count = 0
    for (const key of Object.keys(before)) {
      if (key === exceptKey) continue
      count++
      if (after[key] !== before[key]) kept = false
    }
    return kept && count > 10
  }

  function trackRowsIn(page) {
    const rows = []
    const walk = function(item) {
      // TrackRow itself carries titleTextItem; its inner
      // ArtistLine also carries a track, so key on the row shape.
      if (item.track !== undefined && item.track !== null
          && item.titleTextItem !== undefined
          && item.track.itemType === "episode") rows.push(item)
      for (const child of item.children) walk(child)
    }
    if (page !== null && page !== undefined) walk(page)
    return rows
  }

  function textsIn(item) {
    const out = []
    root.collectTexts(item, out)
    return out.map(t => String(t.text ?? ""))
  }

  function undoEntry(c) {
    const notes = c.notifications ?? []
    for (let i = notes.length - 1; i >= 0; i--) {
      if (notes[i].actionLabel === "Undo") return notes[i]
    }
    return null
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    if (!c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return
    const page = root.pageItem(win)

    if (root.phase === 0) {
      if (!c.accountAuthenticated) {
        c._call("fakeVerifySignIn", { }, function() { }, null)
        return
      }
      c._call("fakeSeedOwned", { count: 12 }, function() {
        c.setPage("home")
        root.phase = 1
      }, function() { done("seed failed") })
      root.waitFrames = 0
      return
    }

    if (root.phase === 1) {
      // Home fully paginated, then capture delegates + scroll.
      if (c.page !== "home" || !c.homeLoaded || c.homeLoading
          || c.homeContinuation !== "" || page === null) {
        if (++root.waitFrames < 240) return
        done("home never settled")
        return
      }
      root.waitFrames = 0
      if (page.flickItem) page.flickItem.contentY = 100
      root.capturedCards = root.cardMap(page)
      root.scrollBefore = page.flickItem ? Math.round(page.flickItem.contentY) : -1
      const target = root.capturedCards["track:home-5"]
      root.targetCard = target ?? null
      kv("home.cardCount", Object.keys(root.capturedCards).length)
      kv("home.targetFound", target !== undefined && target !== null)
      kv("home.scrollBefore", root.scrollBefore)
      c._call("fakeCounts", { }, function(counts) {
        root.browseBefore = Number(counts.browseCount ?? -1)
        kv("home.browseBefore", root.browseBefore)
        root.phase = 2
      }, function() { done("") })
      return
    }

    if (root.phase === 2) {
      const flat = []
      for (const sec of c.homeSections) flat.push(...(sec.items ?? []))
      const item = flat.find(t => String(t.id ?? "") === "home-5")
      const entries = root.menuEntriesFor(c, item, flat)
      kv("home.hasNotInterested",
        entries.some(e => e.id === "notInterested"))
      // Baseline after the menu's own cascade warm-up load, so the
      // delta measures only what the write itself browses.
      c._call("fakeCounts", { }, function(counts) {
        root.browseBefore = Number(counts.browseCount ?? -1)
        root.menuRoot().run("notInterested")
        root.phase = 3
      }, function() { done("") })
      return
    }

    if (root.phase === 3) {
      const card = root.targetCard
      if (card === null || card.height > 0.5) {
        if (++root.waitFrames < 180) return
      }
      root.waitFrames = 0
      const after = root.cardMap(page)
      kv("home.targetCollapsed", card !== null ? card.height < 1 : false)
      kv("home.targetSameDelegate", after["track:home-5"] === card)
      kv("home.identityKept",
        root.identityKept(root.capturedCards, after, "track:home-5"))
      kv("home.scrollAfterHide",
        page !== null && page.flickItem ? Math.round(page.flickItem.contentY) : -1)
      kv("home.hiddenKey", c.isItemHidden({ kind: "track", id: "home-5" }))
      c._call("fakeCounts", { }, function(counts) {
        kv("home.browseAfterHide", Number(counts.browseCount ?? -1))
        kv("home.browseUnchangedAfterHide",
          Number(counts.browseCount ?? -1) === root.browseBefore)
        kv("home.feedbackToken", String(counts.lastFeedbackToken ?? ""))
        root.phase = 4
      }, function() { done("") })
      return
    }

    if (root.phase === 4) {
      const undo = root.undoEntry(c)
      kv("home.undoOffered", undo !== null)
      if (undo !== null && typeof undo.action === "function") undo.action()
      root.phase = 5
      return
    }

    if (root.phase === 5) {
      const card = root.targetCard
      if (card === null || card.height < 100) {
        if (++root.waitFrames < 180) return
      }
      root.waitFrames = 0
      const after = root.cardMap(page)
      kv("home.targetRestored", card !== null ? card.height > 100 : false)
      kv("home.identityKeptAfterUndo",
        root.identityKept(root.capturedCards, after, "track:home-5"))
      kv("home.scrollAfterUndo",
        page !== null && page.flickItem ? Math.round(page.flickItem.contentY) : -1)
      c._call("fakeCounts", { }, function(counts) {
        kv("home.browseAfterUndo", Number(counts.browseCount ?? -1))
        kv("home.browseUnchangedAfterUndo",
          Number(counts.browseCount ?? -1) === root.browseBefore)
        root.phase = 6
      }, function() { done("") })
      return
    }

    if (root.phase === 6) {
      const flat = []
      for (const sec of c.homeSections) flat.push(...(sec.items ?? []))
      const item = flat.find(t => String(t.id ?? "") === "home-17")
      root.targetCard = root.capturedCards["track:home-17"] ?? null
      const entries = root.menuEntriesFor(c, item, flat)
      kv("home.hasHideArtist",
        entries.some(e => e.id === "hideArtist"))
      root.menuRoot().run("hideArtist")
      root.phase = 7
      return
    }

    if (root.phase === 7) {
      const card = root.targetCard
      if (card === null || card.height > 0.5) {
        if (++root.waitFrames < 180) return
      }
      root.waitFrames = 0
      kv("home.artistTargetCollapsed", card !== null ? card.height < 1 : false)
      kv("home.artistOtherVisible",
        root.capturedCards["track:home-5"] !== undefined
          ? root.capturedCards["track:home-5"].height > 100 : false)
      const undo = root.undoEntry(c)
      if (undo !== null && typeof undo.action === "function") undo.action()
      root.phase = 8
      return
    }

    if (root.phase === 8) {
      const card = root.targetCard
      if (card === null || card.height < 100) {
        if (++root.waitFrames < 180) return
      }
      root.waitFrames = 0
      kv("home.artistTargetRestored", card !== null ? card.height > 100 : false)
      c.openItem({ kind: "playlist", id: "VLfake-owned",
                   title: "Fake Owned" })
      root.phase = 9
      return
    }

    if (root.phase === 9) {
      const visible = c.visibleItems(c.detailTracks)
      // Wait for the DetailPage swap itself (and its suggestions
      // load), not just the controller reply: the loader still
      // shows the previous page through the fade.
      if (c.page !== "detail" || c.detailLoading || visible.length !== 12
          || page === null || !page.flickItem
          || page.detailItem === null || page.detailItem === undefined
          || String(page.detailItem.id ?? "") !== "VLfake-owned"
          || (c.suggestionsItems ?? []).length !== 2) {
        if (++root.waitFrames < 240) return
        done("owned detail not ready")
        return
      }
      root.waitFrames = 0
      page.flickItem.contentY = 208
      root.scrollBefore = Math.round(page.flickItem.contentY)
      kv("pl.suggestionsForIdAtOpen", String(c.suggestionsForId ?? ""))
      kv("pl.suggestionsAtOpen", (c.suggestionsItems ?? []).length)
      kv("pl.trackCountBefore", Number(c.detail?.info?.trackCount ?? -1))
      kv("pl.scrollBefore", root.scrollBefore)
      c._call("fakeCounts", { }, function(counts) {
        root.browseBefore = Number(counts.browseCount ?? -1)
        root.phase = 10
      }, function() { done("") })
      return
    }

    if (root.phase === 10) {
      const visible = c.visibleItems(c.detailTracks)
      const item = visible[5]
      const entries = root.menuEntriesFor(c, item, visible)
      kv("pl.hasRemoveEntry",
        entries.some(e => e.id === "removeFromPlaylist"))
      root.menuRoot().run("removeFromPlaylist")
      root.phase = 11
      return
    }

    if (root.phase === 11) {
      const visible = c.visibleItems(c.detailTracks)
      if (visible.length !== 11 && ++root.waitFrames < 180) return
      root.waitFrames = 0
      kv("pl.visibleCount", visible.length)
      kv("pl.trackCountAfterRemove",
        Number(c.detail?.info?.trackCount ?? -1))
      kv("pl.scrollAfterRemove",
        page !== null && page.flickItem ? Math.round(page.flickItem.contentY) : -1)
      kv("pl.removedTitleGone",
        visible.every(t => String(t.title ?? "") !== "Owned 06"))
      c._call("fakeCounts", { }, function(counts) {
        kv("pl.browseAfterRemove", Number(counts.browseCount ?? -1))
        kv("pl.browseBefore", root.browseBefore)
        kv("pl.browseUnchangedAfterRemove",
          Number(counts.browseCount ?? -1) === root.browseBefore)
        kv("pl.lastBrowseAfterRemove", String(counts.lastBrowse ?? ""))
        kv("pl.suggestionsForId", String(c.suggestionsForId ?? ""))
        kv("pl.lastRemove", String(counts.lastRemove ?? ""))
        root.phase = 12
      }, function() { done("") })
      return
    }

    if (root.phase === 12) {
      // Add the first suggestion to the open playlist.
      if ((c.suggestionsItems ?? []).length === 0) {
        if (++root.waitFrames < 180) return
      }
      root.waitFrames = 0
      const adds = []
      root.findAll(page, "suggestionAddButton", adds)
      kv("pl.suggestionButtons", adds.length)
      if (adds.length === 0) { done("no suggestion add button"); return }
      adds[0].clicked()
      root.phase = 13
      return
    }

    if (root.phase === 13) {
      const visible = c.visibleItems(c.detailTracks)
      const appended = visible.length > 0 ? visible[visible.length - 1] : null
      if (appended === null || String(appended.id ?? "") !== "sug-0") {
        if (++root.waitFrames < 180) return
      }
      root.waitFrames = 0
      kv("pl.appendedId", String(appended?.id ?? ""))
      kv("pl.appendedSetId", String(appended?.setVideoId ?? ""))
      kv("pl.trackCountAfterAdd", Number(c.detail?.info?.trackCount ?? -1))
      kv("pl.visibleCountAfterAdd", visible.length)
      kv("pl.scrollAfterAdd",
        page !== null && page.flickItem ? Math.round(page.flickItem.contentY) : -1)
      kv("pl.visibleSuggestions",
        (c.suggestionsItems ?? []).filter(t => !c.isItemHidden(t)).length)
      c._call("fakeCounts", { }, function(counts) {
        kv("pl.browseAfterAdd", Number(counts.browseCount ?? -1))
        kv("pl.browseDeltaAfterAdd",
          Number(counts.browseCount ?? -1) - root.browseBefore)
        kv("pl.appliedLeft", (c._appliedWrites ?? []).length)
        kv("pl.lastBrowse", String(counts.lastBrowse ?? ""))
        kv("pl.browseUnchangedAfterAdd",
          Number(counts.browseCount ?? -1) === root.browseBefore)
        kv("pl.lastAddedSetId", String(counts.lastAddedSetId ?? ""))
        root.phase = 14
      }, function() { done("") })
      return
    }

    if (root.phase === 14) {
      c.openItem({ kind: "podcast", id: "MPSPfakeShow00000001",
                   title: "Fake Show" })
      root.waitFrames = 0
      root.phase = 15
      return
    }

    if (root.phase === 15) {
      if (c.page !== "podcast" || c.podcastLoading
          || root.trackRowsIn(page).length === 0) {
        if (++root.waitFrames < 180) return
      }
      root.waitFrames = 0
      const buttons = []
      const walkButtons = function(item) {
        if (item.label === "Load more" && typeof item.clicked === "function")
          buttons.push(item)
        for (const child of item.children) walkButtons(child)
      }
      walkButtons(page)
      kv("podcast.moreButtons", buttons.length)
      if (buttons.length > 0) buttons[0].clicked()
      root.phase = 16
      return
    }

    if (root.phase === 16) {
      const rows = root.trackRowsIn(page)
      if (rows.length !== 3 && ++root.waitFrames < 180) return
      root.waitFrames = 0
      const heights = rows.map(r => Math.round(r.implicitHeight)).join("|")
      const wrapHeights = rows.map(r => Math.round(r.parent.height)).join("|")
      kv("podcast.heights", heights)
      kv("podcast.wrapHeights", wrapHeights)
      kv("podcast.artistLinesHidden",
        rows.every(r => r.artistLineItem === null
          || r.artistLineItem.visible === false))
      const texts0 = root.textsIn(rows[0])
      const texts1 = root.textsIn(rows[1])
      const texts2 = root.textsIn(rows[2])
      kv("podcast.line2DateOnly", texts0.some(t => t === "Dec 1, 2026"))
      kv("podcast.line2NoShow",
        !texts0.concat(texts1, texts2).some(t => t.indexOf("Fake Show") >= 0))
      const bar0 = root.named(rows[0], "trackProgressBar")
      kv("podcast.barVisible", bar0 !== null ? bar0.visible === true : false)
      kv("podcast.barHeight", bar0 !== null ? bar0.height : -1)
      kv("podcast.remaining", texts0.some(t => t === "17 min left"))
      const bar1 = root.named(rows[1], "trackProgressBar")
      kv("podcast.playedText", texts1.some(t => t === "Played"))
      kv("podcast.playedBarHidden",
        bar1 !== null ? bar1.visible === false : false)
      kv("podcast.descSnippet",
        texts2.some(t => t.indexOf("Podcast episode description 3") === 0))
      root.phase = 17
      return
    }

    if (root.phase === 17) {
      c.setPage("search")
      c.setSearchType("episodes")
      c.editSearchQuery("episode")
      c.runSearch()
      root.waitFrames = 0
      root.phase = 18
      return
    }

    if (root.phase === 18) {
      const rows = root.trackRowsIn(page)
      // The loader still shows the podcast page until the search
      // page swaps in; wait for this search's own rows.
      if (!(c.page === "search" && rows.length === 3
            && String(rows[0].track.title ?? "").indexOf("Search Episode") === 0)
          && ++root.waitFrames < 180) return
      root.waitFrames = 0
      const heights = rows.map(r => Math.round(r.implicitHeight)).join("|")
      kv("searchEp.heights", heights)
      kv("searchEp.artistLinesHidden",
        rows.every(r => r.artistLineItem === null
          || r.artistLineItem.visible === false))
      const texts0 = root.textsIn(rows[0])
      const texts1 = root.textsIn(rows[1])
      const texts2 = root.textsIn(rows[2])
      kv("searchEp.line2", texts0.some(t => t === "Dec 2, 2026 • Fake Show"))
      kv("searchEp.texts0", texts0.join("§"))
      kv("searchEp.texts2", texts2.join("§"))
      kv("searchEp.rowTitles", rows.map(r => String(r.track.title ?? "")).join("|"))
      const bar0 = root.named(rows[0], "trackProgressBar")
      kv("searchEp.barVisible", bar0 !== null ? bar0.visible === true : false)
      kv("searchEp.remaining", texts0.some(t => t === "17 min left"))
      kv("searchEp.playedText", texts1.some(t => t === "Played"))
      kv("searchEp.descSnippet",
        texts2.some(t => t.indexOf("Search episode description 2") === 0))
      kv("searchEp.texts0", texts0.join("§"))
      kv("searchEp.texts2", texts2.join("§"))
      done("")
    }
  }
}
