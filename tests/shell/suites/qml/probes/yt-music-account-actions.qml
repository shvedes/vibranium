pragma ComponentBehavior: Bound

import QtQuick
import qs.features.apps.ytMusic

// Account-actions probe: the remaining YT Music account writes
// against the fake backend.
//   - Owned playlist: drag-reorder moves a row (playlistEdit move,
//     omitted beforeSetVideoId at the end) and reorders locally; a
//     failed move reverts with a notice; "Remove from playlist"
//     (only when the item carries the action) removes the row.
//   - Playlist header: "Delete playlist" behind a two-step
//     confirm leaves the page and the sidebar list refreshes.
//   - History: "Remove from history" (only with the action)
//     removes the row.
//   - Search All: the topResult item renders as the hero card
//     (art, title, type line, primary action), never repeated in
//     its section's card group; a top song hero plays instead.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }
  property int phase: 0
  property int waitFrames: 0
  property var timer: null
  property var menuObj: null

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

  function titles(tracks) {
    // Visible titles only: in-place removals hide by key and keep
    // the underlying model intact.
    const c = YtMusicApp.controller
    return (tracks ?? []).filter(
      t => c === null || c === undefined || !c.isItemHidden(t))
      .map(t => String(t.title ?? "")).join("|")
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    if (!c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return

    if (root.phase === 0) {
      if (!c.accountAuthenticated) {
        c._call("fakeVerifySignIn", { }, function() { }, null)
        return
      }
      c.openItem({ kind: "playlist", id: "VLfake-owned",
                   title: "Fake Owned" })
      root.waitFrames = 0
      root.phase = 1
      return
    }
    if (root.phase === 1) {
      // Owned detail loaded and swapped into the loader; menu
      // entries follow the action rule.
      const trackRows = []
      const collectRows = function(item) {
        if (item.detailsMode === true && item.track !== null
            && item.track !== undefined) trackRows.push(item)
        for (const child of item.children) collectRows(child)
      }
      collectRows(win.pageLoaderItem)
      if (c.page !== "detail" || c.detailLoading
          || c.detailTracks.length !== 3 || trackRows.length === 0
          || root.menuRoot() === null) {
        if (++root.waitFrames < 180) return
        done("owned detail UI not found")
        return
      }
      root.waitFrames = 0
      kv("owned.titles", root.titles(c.detailTracks))
      kv("owned.rowCount", trackRows.length)
      kv("owned.gripVisible", trackRows.length > 0
        && trackRows[0].reorderHandleItem !== null
        && trackRows[0].reorderHandleItem.visible === true)
      // An item lacking removeFromPlaylist never shows the entry.
      const lacking = Object.assign({}, c.detailTracks[0], {
        actions: (c.detailTracks[0].actions ?? []).filter(
          a => a !== "removeFromPlaylist") })
      let entries = root.menuEntriesFor(c, lacking, c.detailTracks)
      kv("owned.lackingRemoveShown",
        entries.some(e => e.id === "removeFromPlaylist"))
      const m = root.menuRoot()
      // The real row shows it, and run() removes through it.
      entries = root.menuEntriesFor(c, c.detailTracks[2], c.detailTracks)
      kv("owned.hasRemoveEntry",
        entries.some(e => e.id === "removeFromPlaylist"))
      kv("owned.removeLabel", (entries.find(
        e => e.id === "removeFromPlaylist") ?? {}).label ?? "")
      kv("owned.removeBtnPresent",
        root.named(trackRows[2], "trackRowRemoveFromPlaylistButton") !== null)
      m.run("removeFromPlaylist")
      root.phase = 2
      return
    }
    if (root.phase === 2) {
      if (root.titles(c.detailTracks) !== "Owned One|Owned Two"
          && ++root.waitFrames < 180) return
      root.waitFrames = 0
      kv("owned.afterRemove", root.titles(c.detailTracks))
      c._call("fakeCounts", { }, function(counts) {
        kv("owned.lastRemove", String(counts.lastRemove ?? ""))
      }, function() { })
      root.phase = 3
      return
    }
    if (root.phase === 3) {
      // Failed move first (revert + notice): arm the fake error,
      // then drag row 0 onto row 1 through the shared engine.
      c._call("fakeMoveError", { value: true }, function() { }, null)
      root.phase = 4
      return
    }
    if (root.phase === 4) {
      const engines = []
      root.findAll(win.pageLoaderItem, "playlistReorderColumn", engines)
      const engine = engines.find(e => (e.rows ?? []).length === 2)
      const rows = []
      const collectRows = function(item) {
        if (item.detailsMode === true && item.track !== null
            && item.track !== undefined) rows.push(item)
        for (const child of item.children) collectRows(child)
      }
      collectRows(win.pageLoaderItem)
      if (engine === undefined || rows.length === 0) {
        if (++root.waitFrames < 180) return
        done("reorder engine not found")
        return
      }
      root.waitFrames = 0
      const grip = rows[0].reorderHandleItem
      const y0 = grip.mapToItem(null, grip.width / 2, grip.height / 2).y
      engine.beginDrag(0, y0)
      engine.updateDrag(y0 + 52)
      engine.endDrag()
      root.phase = 5
      return
    }
    if (root.phase === 5) {
      if (c.librarySaveBusy && ++root.waitFrames < 180) return
      if (!c.librarySaveBusy
          && String(c.notifyText ?? "").indexOf("Couldn't move") !== 0
          && root.waitFrames < 180) { root.waitFrames++; return }
      root.waitFrames = 0
      kv("owned.afterFailedMove", root.titles(c.detailTracks))
      kv("owned.failedMoveNotice", String(c.notifyText ?? ""))
      c._call("fakeMoveError", { value: false }, function() { }, null)
      root.phase = 6
      return
    }
    if (root.phase === 6) {
      // Successful move to the end: beforeSetVideoId omitted.
      const engines = []
      root.findAll(win.pageLoaderItem, "playlistReorderColumn", engines)
      const engine = engines.find(e => (e.rows ?? []).length === 2)
      const rows = []
      const collectRows = function(item) {
        if (item.detailsMode === true && item.track !== null
            && item.track !== undefined) rows.push(item)
        for (const child of item.children) collectRows(child)
      }
      collectRows(win.pageLoaderItem)
      if (engine === undefined || rows.length === 0) {
        if (++root.waitFrames < 180) return
        done("reorder engine not found (move)")
        return
      }
      root.waitFrames = 0
      const grip = rows[0].reorderHandleItem
      const y0 = grip.mapToItem(null, grip.width / 2, grip.height / 2).y
      engine.beginDrag(0, y0)
      engine.updateDrag(y0 + 52)
      engine.endDrag()
      root.phase = 7
      return
    }
    if (root.phase === 7) {
      if (root.titles(c.detailTracks) !== "Owned Two|Owned One"
          && ++root.waitFrames < 180) return
      root.waitFrames = 0
      kv("owned.afterMove", root.titles(c.detailTracks))
      c._call("fakeCounts", { }, function(counts) {
        kv("owned.lastMoveSet", String(counts.lastMoveSet ?? ""))
        kv("owned.lastMoveBefore", String(counts.lastMoveBefore ?? ""))
        kv("owned.serverOrder", String(counts.ownedTrackIds ?? ""))
      }, function() { })
      root.phase = 8
      return
    }
    if (root.phase === 8) {
      // Delete playlist behind the two-step confirm.
      const btn = root.named(win.pageLoaderItem,
        "detailDeletePlaylistButton")
      root.waitFrames++
      if (btn === null && root.waitFrames < 180) return
      root.waitFrames = 0
      kv("delete.visible", btn !== null ? btn.visible === true : false)
      kv("delete.labelBefore", btn !== null ? String(btn.label ?? "") : "")
      kv("delete.sidebarBeforeHasOwned",
        (c.sidebarPlaylists ?? []).some(
          p => String(p.id ?? "") === "VLfake-owned"))
      if (btn === null) { done("delete button missing"); return }
      btn.clicked()
      kv("delete.armed", btn.label)
      kv("delete.stillOnPage", c.page)
      btn.clicked()
      root.phase = 9
      return
    }
    if (root.phase === 9) {
      if (c.page === "detail" && ++root.waitFrames < 180) return
      const sidebarIds = (c.sidebarPlaylists ?? []).map(
        p => String(p.id ?? ""))
      if (sidebarIds.indexOf("VLfake-owned") >= 0
          && ++root.waitFrames < 180) return
      root.waitFrames = 0
      kv("delete.pageAfter", c.page)
      kv("delete.cacheForgotten",
        Object.keys(c._detailCache).indexOf("playlist|VLfake-owned") < 0)
      c._call("fakeCounts", { }, function(counts) {
        kv("delete.lastPlaylistId",
          String(counts.lastDeletePlaylistId ?? ""))
        const ids = (c.sidebarPlaylists ?? []).map(p => String(p.id ?? ""))
        kv("delete.sidebarHasOwned", ids.indexOf("VLfake-owned") >= 0)
        root.phase = 10
      }, function() { done("") })
      return
    }
    if (root.phase === 10) {
      c.setPage("library")
      root.waitFrames = 0
      root.phase = 11
      return
    }
    if (root.phase === 11) {
      const page = c.librarySegPage("history")
      const items = page !== null
        ? c._flattenKind(page.sections ?? [], "track") : []
      if (items.length === 0 && ++root.waitFrames < 180) return
      root.waitFrames = 0
      kv("history.before", root.titles(items))
      const lacking = Object.assign({}, items[1], {
        actions: (items[1].actions ?? []).filter(
          a => a !== "removeFromHistory") })
      let entries = root.menuEntriesFor(c, lacking, items)
      kv("history.lackingRemoveShown",
        entries.some(e => e.id === "removeFromHistory"))
      entries = root.menuEntriesFor(c, items[1], items)
      kv("history.hasRemoveEntry",
        entries.some(e => e.id === "removeFromHistory"))
      root.menuRoot().run("removeFromHistory")
      root.phase = 12
      return
    }
    if (root.phase === 12) {
      const page = c.librarySegPage("history")
      const items = page !== null
        ? c._flattenKind(page.sections ?? [], "track") : []
      if (root.titles(items) !== "History One|History Three"
          && ++root.waitFrames < 180) return
      root.waitFrames = 0
      kv("history.afterRemove", root.titles(items))
      c._call("fakeCounts", { }, function(counts) {
        kv("history.lastTokens", String(counts.lastHistoryTokens ?? ""))
        kv("history.serverIds", String(counts.historyTrackIds ?? ""))
      }, function() { })
      root.phase = 13
      return
    }
    if (root.phase === 13) {
      c.setPage("search")
      c.setSearchType("all")
      c.editSearchQuery("fake top")
      c.runSearch()
      root.waitFrames = 0
      root.phase = 14
      return
    }
    if (root.phase === 14) {
      const hero = root.named(win.pageLoaderItem, "searchTopResultHero")
      root.waitFrames++
      if ((hero === null || String(hero.item?.title ?? "") !== "Fake Top Artist")
          && root.waitFrames < 180) return
      root.waitFrames = 0
      kv("hero.found", hero !== null)
      kv("hero.title", hero !== null ? String(hero.item?.title ?? "") : "")
      kv("hero.typeLine", hero !== null ? String(hero.typeLine ?? "") : "")
      const texts = []
      root.collectTexts(hero, texts)
      kv("hero.titleTextFound", texts.some(t => t.text === "Fake Top Artist"))
      kv("hero.typeTextFound",
        texts.some(t => String(t.text ?? "").indexOf("Artist") === 0))
      const action = root.named(hero, "searchTopResultAction")
      kv("hero.actionLabel", action !== null ? String(action.label ?? "") : "")
      // Not repeated as a card in its section's card group.
      // (Only effectively visible cards count: the invisible
      // filtered-mode views still instantiate their delegates.)
      const cards = []
      const effVisible = function(item) {
        let cur = item
        while (cur !== null && cur !== undefined) {
          if (cur.visible === false) return false
          cur = cur.parent
        }
        return true
      }
      const collectCards = function(item) {
        if (item.titleTextItem !== undefined && item.titleTextItem !== null
            && item.titleTextItem.text === "Fake Top Artist"
            && effVisible(item))
          cards.push(item)
        for (const child of item.children) collectCards(child)
      }
      collectCards(win.pageLoaderItem)
      kv("hero.cardRepeats", cards.length)
      // Its top songs remain as rows below the hero.
      const songRows = []
      const collectSongs = function(item) {
        if (item.detailsMode === true && item.track !== null
            && item.track !== undefined
            && String(item.track.title ?? "").indexOf("searchall") === 0)
          songRows.push(item)
        for (const child of item.children) collectSongs(child)
      }
      collectSongs(win.pageLoaderItem)
      kv("hero.topSongsBelow", songRows.length)
      root.phase = 15
      return
    }
    if (root.phase === 15) {
      // A top song hero plays (primary action Play, not Open).
      c.searchSections = [{ title: "", items: [
        { kind: "track", id: "topSong0001", title: "Top Song Hero",
          artist: "Fake Top Artist", durationSec: 100,
          artworkUrl: "", topResult: true,
          actions: ["play", "playNext", "addToQueue", "copyLink"] },
        { kind: "track", id: "topSong0002", title: "Second Song",
          artist: "Fake Top Artist", durationSec: 100, artworkUrl: "",
          actions: ["play"] } ] }]
      root.waitFrames = 0
      root.phase = 16
      return
    }
    if (root.phase === 16) {
      const hero = root.named(win.pageLoaderItem, "searchTopResultHero")
      root.waitFrames++
      if ((hero === null || String(hero.item?.title ?? "") !== "Top Song Hero")
          && root.waitFrames < 180) return
      root.waitFrames = 0
      const action = root.named(hero, "searchTopResultAction")
      kv("hero.songActionLabel",
        action !== null ? String(action.label ?? "") : "")
      kv("hero.songTypeLine",
        hero !== null ? String(hero.typeLine ?? "") : "")
      if (action !== null) action.clicked()
      root.phase = 17
      return
    }
    if (root.phase === 17) {
      if (String(c.currentTrack?.id ?? "") !== "topSong0001"
          && ++root.waitFrames < 180) return
      kv("hero.songPlayedFirst", String(c.currentTrack?.id ?? ""))
      // Restore the fake All reply and open the artist hero.
      c.runSearch()
      root.waitFrames = 0
      root.phase = 18
      return
    }
    if (root.phase === 18) {
      const hero = root.named(win.pageLoaderItem, "searchTopResultHero")
      root.waitFrames++
      if ((hero === null || String(hero.item?.title ?? "") !== "Fake Top Artist")
          && root.waitFrames < 180) return
      root.waitFrames = 0
      const action = root.named(hero, "searchTopResultAction")
      if (action !== null) action.clicked()
      root.phase = 19
      return
    }
    if (root.phase === 19) {
      if (!(c.page === "detail"
            && String(c.detailItem?.id ?? "") === "UCfakeTopArtist000000001")
          && ++root.waitFrames < 180) return
      kv("hero.openedArtist", String(c.detailItem?.id ?? ""))
      done("")
    }
  }
}
