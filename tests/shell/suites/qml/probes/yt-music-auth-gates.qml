pragma ComponentBehavior: Bound

import QtQuick
import qs.common
import qs.features.apps.ytMusic

// Auth-gates probe: login-dependent controls stay visible but inert
// signed out (Liked rail tab, playback-bar Like, detail save heart
// and Subscribe, track-row heart), each disabled tip carrying the
// controller's one sign-in reason; the keyboard walk skips the
// disabled tab and setPage refuses the Liked page. Signing in
// (fakeVerifySignIn) re-enables them. Drives the real facade window
// against the fake private backend, residency-probe style.
Item {
  id: root

  function kv(key, value) { console.log("##KV## " + key + "=" + value) }
  property int phase: 0
  property int waitFrames: 0
  property var timer: null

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

  property var popup: null
  property var editPopup: null
  property bool secondDone: false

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

  function findLockTip(win) {
    const lockRow = win.railLockRow
    if (lockRow === null || lockRow === undefined) return null
    const hits = []
    // ToolTips reparent onto the window content item, beside (not
    // inside) the window content root.
    const host = win.surface !== null && win.surface !== undefined
      && win.surface.contentItem !== null
      && win.surface.contentItem !== undefined
      ? win.surface.contentItem : win.contentRoot
    root.collectTips(host, lockRow, hits)
    return hits.length > 0 ? hits[0] : null
  }

  function collectTips(item, anchor, out) {
    if (item === null || item === undefined) return
    if (item.anchorItem === anchor && typeof item.text === "string"
        && typeof item.open === "boolean") out.push(item)
    for (const child of item.children)
      root.collectTips(child, anchor, out)
  }

  function named(item, name) {
    if (item === null || item === undefined) return null
    if (item.objectName === name) return item
    for (const child of item.children) {
      const match = root.named(child, name)
      if (match !== null) return match
    }
    return null
  }

  function likedTab(win) {
    for (let i = 0; i < win.tabs.length; i++) {
      if (win.tabs[i].key === "liked") return win.tabs[i]
    }
    return null
  }

  function tick() {
    const c = YtMusicApp.controller
    if (c === null || c === undefined) return
    if (!c.backendReady) return
    const win = YtMusicApp.contentView
    if (win === null || win === undefined) return

    if (root.phase === 0) {
      const tab = root.likedTab(win)
      kv("auth.tabs", win.tabKeys.join(","))
      kv("auth.likedTabPresent", tab !== null)
      kv("auth.likedDisabled", tab !== null ? tab.disabled === true : false)
      kv("auth.likedTip", tab !== null ? String(tab.disabledTip ?? "") : "")
      kv("auth.reasonSignedOut", c.signInRequiredReason)
      const like = root.named(win.playbackBarItem, "ytMusicLikeButton")
      const dislike = root.named(win.playbackBarItem, "ytMusicDislikeButton")
      kv("auth.dislikeVisible", dislike !== null ? dislike.visible === true : false)
      kv("auth.dislikeTipSignedOut",
        dislike !== null ? String(dislike.disabledTip ?? "") : "")
      kv("auth.likeVisible", like !== null ? like.visible === true : false)
      kv("auth.likeLive", like !== null ? like.live === true : false)
      kv("auth.likeDisabledTip", like !== null ? String(like.disabledTip ?? "") : "")
      c.setPage("liked")
      kv("auth.pageAfterSetPageLiked", c.page)
      win.activateNav("liked")
      kv("auth.pageAfterNavLiked", c.page)
      c.setPage("local")
      win.stepTab(1)
      kv("auth.walkPastLocal", c.page)
      c.openItem({ kind: "album", id: "MPREfake-album", title: "Fake Album" })
      root.phase = 1
      return
    }
    if (root.phase === 1) {
      if (c.detailLoading || c.page !== "detail") return
      const page = win.pageLoaderItem
      const save = root.named(page, "detailLibrarySaveButton")
      // The page loader swaps on the window fade, after the reply.
      root.waitFrames++
      if (save === null && root.waitFrames < 60) return
      root.waitFrames = 0
      kv("auth.saveVisible", save !== null ? save.visible === true : false)
      kv("auth.saveLive", save !== null ? save.live === true : false)
      kv("auth.saveDisabledTip", save !== null ? String(save.disabledTip ?? "") : "")
      const heart = root.named(page, "trackRowLikeButton")
      kv("auth.trackHeartFound", heart !== null)
      kv("auth.trackHeartDisabledTip",
        heart !== null ? String(heart.disabledTip ?? "") : "")
      const heading = root.named(page, "stickyPageHeading")
      kv("detail.coverScaleAlbum",
        win.pageLoaderItem?.item?.coverScale)
      kv("detail.titleSizeAlbum",
        heading !== null ? heading.font.pixelSize : -1)
      const border = root.named(page, "stickyBarBorder")
      kv("detail.borderHeroHidden", border !== null && border.visible === false)
      c.openItem({ kind: "artist", id: "UCfake-artist", title: "Fake Artist" })
      root.phase = 2
      return
    }
    if (root.phase === 2) {
      if (c.detailLoading || c.page !== "detail") return
      const sub = root.named(win.pageLoaderItem, "detailSubscribeButton")
      root.waitFrames++
      if (sub === null && root.waitFrames < 60) return
      root.waitFrames = 0
      kv("auth.subscribeVisible", sub !== null ? sub.visible === true : false)
      kv("auth.subscribeLive", sub !== null ? sub.live === true : false)
      kv("auth.subscribeDisabledTip",
        sub !== null ? String(sub.disabledTip ?? "") : "")
      const playBtn = root.named(win.pageLoaderItem, "detailPlayButton")
      const dlBtn = root.named(win.pageLoaderItem, "collectionDownloadButton")
      kv("detail.artistOrder",
        playBtn !== null && sub !== null && dlBtn !== null
          && playBtn.x < sub.x && sub.x < dlBtn.x)
      kv("detail.artistPlayHeight",
        playBtn !== null ? playBtn.implicitHeight : -1)
      kv("detail.artistButtonScale",
        playBtn !== null ? playBtn.textScale : -1)
      c._call("fakeSetAccount", { state: "invalid" }, function() { }, null)
      root.phase = 3
      return
    }
    if (root.phase === 3) {
      if (c.accountState !== "invalid") return
      kv("auth.reasonInvalid", c.signInRequiredReason)
      const tab = root.likedTab(win)
      kv("auth.likedTipInvalid", tab !== null ? String(tab.disabledTip ?? "") : "")
      c._call("fakeSetAccount", { state: "verifying" }, function() { }, null)
      root.phase = 4
      return
    }
    if (root.phase === 4) {
      if (c.accountState !== "verifying") return
      kv("auth.reasonVerifying", c.signInRequiredReason)
      c._call("fakeVerifySignIn", { }, function() { }, null)
      root.phase = 5
      return
    }
    if (root.phase === 5) {
      if (!c.accountAuthenticated) return
      const tab = root.likedTab(win)
      kv("auth.likedEnabledSignedIn",
        tab !== null ? tab.disabled !== true : false)
      kv("auth.likedTipSignedIn", tab !== null ? String(tab.disabledTip ?? "") : "")
      kv("auth.reasonSignedIn", c.signInRequiredReason)
      c.setPage("liked")
      kv("auth.pageLikedSignedIn", c.page)
      c._call("fakeSetTrack", { trackId: "fake-track-1" }, function() { }, null)
      root.phase = 6
      return
    }
    if (root.phase === 6) {
      if (String(c.currentTrack?.id ?? "") !== "fake-track-1") return
      const like = root.named(win.playbackBarItem, "ytMusicLikeButton")
      kv("auth.likeLiveSignedIn", like !== null ? like.live === true : false)
      kv("auth.likeTipSignedIn", like !== null ? String(like.disabledTip ?? "") : "")
      // Optimistic flip: the state reads liked the same turn,
      // with the real glyph (no update spinner) while in flight.
      c.setLiked("fake-track-1", true)
      kv("like.optimisticLiked", c.liked === true)
      kv("like.glyphWhileBusy", like !== null ? String(like.name ?? "") : "")
      kv("like.spinningWhileBusy", like !== null && like.iconSpinning === true)
      root.phase = 65
      return
    }
    if (root.phase === 65) {
      if (c.likedBusy) return
      c._call("fakeSetLikedError", { value: true }, function() {
        c.setLiked("fake-track-1", false)
        root.phase = 66
      }, function() { done("") })
      return
    }
    if (root.phase === 66) {
      root.waitFrames++
      if ((c.likedBusy || c.likeErrorText === "")
          && root.waitFrames < 120) return
      kv("like.revertedAfterRefusal", c.liked === true)
      kv("like.errorAfterRefusal", c.likeErrorText !== "")
      c._call("fakeSetLikedError", { value: false }, function() { }, null)
      const lyricsBtn = root.named(win.playbackBarItem, "ytMusicLyricsButton")
      kv("auth.lyricsColorIdle",
        lyricsBtn !== null ? String(lyricsBtn.colorKey ?? "") : "")
      kv("auth.lyricsTip",
        lyricsBtn !== null ? String(lyricsBtn.tipText ?? "") : "")
      c.toggleLyrics()
      kv("auth.lyricsVisibleOpen", c.lyricsVisible === true)
      kv("auth.lyricsColorOpen",
        lyricsBtn !== null ? String(lyricsBtn.colorKey ?? "") : "")
      c.toggleLyrics()
      kv("auth.lyricsColorClosed",
        lyricsBtn !== null ? String(lyricsBtn.colorKey ?? "") : "")
      const queueBtn = root.named(win.playbackBarItem, "ytMusicQueueButton")
      kv("auth.queueColorIdle",
        queueBtn !== null ? String(queueBtn.colorKey ?? "") : "")
      kv("auth.queueIcon",
        queueBtn !== null ? String(queueBtn.name ?? "") : "")
      c.toggleQueuePanel()
      root.phase = 8
      return
    }
    if (root.phase === 8) {
      if (!c.queuePanelPref) return
      const queueBtn = root.named(win.playbackBarItem, "ytMusicQueueButton")
      kv("auth.queueColorOpen",
        queueBtn !== null ? String(queueBtn.colorKey ?? "") : "")
      c.toggleQueuePanel()
      root.phase = 9
      return
    }
    if (root.phase === 9) {
      if (c.queuePanelPref) return
      const queueBtn = root.named(win.playbackBarItem, "ytMusicQueueButton")
      kv("auth.queueColorClosed",
        queueBtn !== null ? String(queueBtn.colorKey ?? "") : "")
      root.waitFrames = 0
      root.phase = 7
      return
    }
    if (root.phase === 7) {
      // The Liked page swaps in through the window fade; wait for
      // its track rows (bounded, then report what was found).
      const heart = root.named(win.pageLoaderItem, "trackRowLikeButton")
      root.waitFrames++
      if (heart === null && root.waitFrames < 60) return
      kv("auth.trackHeartSignedInFound", heart !== null)
      root.phase = 10
      return
    }
    if (root.phase === 10) {
      c.setPage("library")
      root.waitFrames = 0
      root.phase = 11
      return
    }
    if (root.phase === 11) {
      if (c.page !== "library" || c.libraryLoading) return
      if (c.librarySegPage("playlists") === null) return
      const tile = root.named(win.pageLoaderItem, "createPlaylistTile")
      root.waitFrames++
      if (tile === null && root.waitFrames < 120) return
      kv("lib.tileFound", tile !== null)
      kv("lib.tileAvailable", tile !== null && tile.unavailable !== true)
      let titleCount = 0
      const texts = []
      root.collectTexts(win.pageLoaderItem, texts)
      for (let i = 0; i < texts.length; i++) {
        if (texts[i].text === "Library"
            && texts[i].font?.pixelSize === 40) titleCount++
      }
      kv("lib.titleAbsent", titleCount === 0)
      if (tile === null) { done(""); return }
      tile.clicked()
      const popup = root.named(win.pageLoaderItem, "createPlaylistDialog")
      kv("lib.popupOpened", popup !== null && popup.opened === true)
      if (popup === null) { done(""); return }
      root.popup = popup
      const before = []
      const secs = c.librarySegSections("playlists")
      for (let s = 0; s < secs.length; s++)
        for (let i = 0; i < (secs[s].items ?? []).length; i++)
          before.push(String(secs[s].items[i].id ?? ""))
      kv("lib.playlistsBefore", before.join("|"))
      popup.nameDraft = "Probe Playlist"
      popup.submit()
      root.phase = 12
      return
    }
    if (root.phase === 12) {
      root.waitFrames++
      if (c.librarySaveBusy && root.waitFrames < 120) return
      if (root.popup !== null && root.popup.opened === true
          && root.waitFrames < 120) return
      // The segment reload after create must surface the new card
      // without leaving the page.
      const secs = c.librarySegSections("playlists")
      let refreshed = false
      for (let s = 0; s < secs.length; s++)
        for (let i = 0; i < (secs[s].items ?? []).length; i++)
          if (String(secs[s].items[i].id ?? "") === "VLfake-created")
            refreshed = true
      if (!refreshed && root.waitFrames < 144) return
      kv("lib.playlistsRefreshed", refreshed)
      kv("lib.popupClosed", root.popup !== null && root.popup.opened === false)
      kv("lib.busyCleared", c.librarySaveBusy === false)
      root.secondDone = false
      c.createPlaylist("Second Probe", function(result, error) {
        void result
        root.secondDone = error === null || error === undefined
      })
      root.waitFrames = 0
      root.phase = 13
      return
    }
    if (root.phase === 13) {
      root.waitFrames++
      if (!root.secondDone && root.waitFrames < 120) return
      const secs = c.librarySegSections("playlists")
      let refreshed2 = false
      for (let s = 0; s < secs.length; s++)
        for (let i = 0; i < (secs[s].items ?? []).length; i++)
          if (String(secs[s].items[i].id ?? "") === "VLfake-created-2")
            refreshed2 = true
      if (!refreshed2 && root.waitFrames < 144) return
      kv("lib.secondCreateRefreshed", refreshed2)
      const lockTip = root.findLockTip(win)
      kv("lock.tipUnlocked", lockTip !== null ? String(lockTip.text ?? "") : "")
      c.setSetting("sidebarLocked", true)
      root.waitFrames = 0
      root.phase = 14
      return
    }
    if (root.phase === 14) {
      root.waitFrames++
      const lockRow = win.railLockRow
      if (lockRow === null || lockRow === undefined || lockRow.locked !== true) {
        if (root.waitFrames < 120) return
      }
      const tip = root.findLockTip(win)
      kv("lock.tipLocked", tip !== null ? String(tip.text ?? "") : "")
      c.openItem({ kind: "playlist", id: "VLfake-owned", title: "Fake Owned",
                    artworkUrl: "https://i.ytimg.com/fake-playlist-old.jpg" })
      root.waitFrames = 0
      root.phase = 15
      return
    }
    if (root.phase === 15) {
      if (c.page !== "detail" || c.detailLoading) return
      const editBtn = root.named(win.pageLoaderItem, "detailEditButton")
      root.waitFrames++
      if (editBtn === null && root.waitFrames < 120) return
      kv("edit.visible", editBtn !== null ? editBtn.visible === true : false)
      kv("edit.live", editBtn !== null ? editBtn.live === true : false)
      const playBtn2 = root.named(win.pageLoaderItem, "detailPlayButton")
      const dlBtn2 = root.named(win.pageLoaderItem, "collectionDownloadButton")
      kv("edit.playlistOrder",
        editBtn !== null && playBtn2 !== null && dlBtn2 !== null
          && playBtn2.x < editBtn.x && editBtn.x < dlBtn2.x)
      if (editBtn === null) { done(""); return }
      editBtn.clicked()
      const popup = root.named(win.pageLoaderItem, "editPlaylistDialog")
      kv("edit.popupOpened", popup !== null && popup.opened === true)
      kv("edit.prefilledName", popup !== null ? String(popup.nameDraft ?? "") : "")
      kv("edit.prefilledDesc",
        popup !== null ? String(popup.descriptionDraft ?? "") : "")
      kv("edit.artworkTileFound",
        root.named(win.pageLoaderItem, "editPlaylistArtworkTile") !== null)
      kv("edit.canSubmitClean", popup !== null ? popup.canSubmit === true : false)
      if (popup === null) { done(""); return }
      root.editPopup = popup
      const privateButton = root.named(popup, "playlistPrivacy-private")
      const unlistedButton = root.named(popup, "playlistPrivacy-unlisted")
      const publicButton = root.named(popup, "playlistPrivacy-public")
      kv("edit.privacyChoices", privateButton?.selected === true
        && unlistedButton?.selected === false && publicButton?.selected === false)
      if (unlistedButton !== null) unlistedButton.clicked()
      kv("edit.canSubmitPrivacyOnly", popup.canSubmit === true && popup.privacyDraft === "unlisted")
      popup.nameDraft = "Renamed Probe"
      popup.descriptionDraft = "New desc"
      popup.artworkPath = "/tmp/fake-cover.jpg"
      kv("edit.canSubmitDirty", popup.canSubmit === true)
      popup.submit()
      root.waitFrames = 0
      root.phase = 16
      return
    }
    if (root.phase === 16) {
      root.waitFrames++
      if (c.librarySaveBusy && root.waitFrames < 120) return
      if (root.editPopup !== null && root.editPopup.opened === true
          && root.waitFrames < 120) return
      const cover = root.named(win.pageLoaderItem, "detailHeaderArtwork")
      const coverUpdated = cover?.headerArtUrl === "https://i.ytimg.com/fake-banner-wide.jpg"
        && cover?.status === Image.Ready
      if (!coverUpdated && root.waitFrames < 120) return
      kv("edit.coverUpdated", coverUpdated)
      kv("edit.popupClosed",
        root.editPopup !== null && root.editPopup.opened === false)
      const editButton = root.named(win.pageLoaderItem, "detailEditButton")
      if (editButton !== null) editButton.clicked()
      kv("edit.reopenedFacts", root.editPopup?.opened === true
        && root.editPopup?.privacyDraft === "unlisted"
        && root.editPopup?.artworkUrl === cover?.headerArtUrl)
      if (root.editPopup !== null) root.editPopup.close()
      c._call("fakeCounts", {}, function(counts) {
        kv("edit.lastTitle", String(counts.lastEditTitle ?? ""))
        kv("edit.lastDesc", String(counts.lastEditDescription ?? ""))
        kv("edit.lastThumb", String(counts.lastEditThumbnailPath ?? ""))
        kv("edit.lastPrivacy", String(counts.lastEditPrivacy ?? ""))
        c._call("fakeBrowseCounts", {}, function(bc) {
          kv("lib.subscriptionsBrowsed",
            (bc.librarySubs?.subscriptions ?? 0) >= 1)
        }, function() { })
        c.openItem({ kind: "playlist", id: "VLfake-empty",
                     title: "Fake Empty" })
        root.waitFrames = 0
        root.phase = 17
      }, function() { done("") })
      return
    }
    if (root.phase === 17) {
      root.waitFrames++
      const loaded = c.page === "detail" && !c.detailLoading
        && String(c.detailItem?.id ?? "") === "VLfake-empty"
        && c.detailTracks.length === 0
        && String(c.detailContinuation ?? "") === ""
      if (!loaded && root.waitFrames < 120) return
      const dlBtn = root.named(win.pageLoaderItem, "collectionDownloadButton")
      const playBtn = root.named(win.pageLoaderItem, "detailPlayButton")
      kv("empty.loaded", loaded)
      kv("empty.dlLive", dlBtn !== null ? dlBtn.live === true : false)
      kv("empty.playLive", playBtn !== null ? playBtn.live === true : false)
      kv("empty.dlEnabled", dlBtn !== null ? dlBtn.enabled === true : false)
      kv("empty.dlActionable", dlBtn !== null ? dlBtn.actionable === true : false)
      c._call("fakeSetError", { message: "Probe error",
        code: "provider-unavailable", scope: "request", retryable: false },
        function() { }, function() { })
      root.waitFrames = 0
      root.phase = 18
      return
    }
    if (root.phase === 18) {
      root.waitFrames++
      const banner = root.named(win.contentRoot, "ytMusicErrorBanner")
      if (banner === null || banner.errorShown !== true
          || banner.visible !== true) {
        if (root.waitFrames < 120) return
      }
      kv("banner.found", banner !== null)
      kv("banner.opaque", banner !== null ? banner.color.a : -1)
      kv("banner.zValue", banner !== null ? banner.z : -1)
      c.openItem({ kind: "playlist", id: "VLownedFixture01",
                   title: "Owned Fixture" })
      root.waitFrames = 0
      root.phase = 19
      return
    }
    if (root.phase === 19) {
      root.waitFrames++
      if (c.page !== "detail" || c.detailLoading
          || c.suggestionsItems.length === 0) {
        if (root.waitFrames < 120) return
      }
      const adds = []
      root.findAll(win.pageLoaderItem, "suggestionAddButton", adds)
      kv("sug.rowsBefore", adds.length)
      if (adds.length === 0) { done(""); return }
      adds[0].clicked()
      root.waitFrames = 0
      root.phase = 20
      return
    }
    if (root.phase === 20) {
      root.waitFrames++
      // The added suggestion collapses in place (hidden overlay);
      // the batch array itself is untouched.
      const visibleSug = c.suggestionsItems.filter(
        t => !c.isItemHidden(t)).length
      if (visibleSug !== 1 && root.waitFrames < 120) return
      kv("sug.afterAdd", visibleSug)
      kv("sug.appendedToDetail", c.detailTracks.some(
        t => String(t?.id ?? "") === "sug-0"))
      const refresh = root.named(win.pageLoaderItem,
        "suggestionsRefreshButton")
      kv("sug.refreshFound", refresh !== null)
      if (refresh !== null) refresh.clicked()
      root.waitFrames = 0
      root.phase = 21
      return
    }
    if (root.phase === 21) {
      root.waitFrames++
      const title = String(c.suggestionsItems[0]?.title ?? "")
      if (title !== "sug 3" && root.waitFrames < 120) return
      kv("sug.refreshedTitle", title)
      c._call("fakeCounts", {}, function(counts) {
        kv("sug.lastEditPlaylistId", String(counts.lastEditPlaylistId ?? ""))
        kv("sug.lastEditAdd", String(counts.lastEditAdd ?? ""))
        // Rail Home while already home: mood resets instantly.
        c.setPage("home")
        c.tapHomeChip({ selected: false, params: "chipx", deselectParams: "" })
        kv("home.moodSet", c.homeMoodParams)
        win.activateNav("home")
        kv("home.paramsAfterRailHome", c.homeMoodParams)
        kv("home.sectionsKeptAfterRailHome", c.homeSections.length > 0)
        root.waitFrames = 0
        root.phase = 22
      }, function() { done("") })
      return
    }
    if (root.phase === 22) {
      root.waitFrames++
      if ((c.homeLoading || c.homeSections.length === 0)
          && root.waitFrames < 120) return
      kv("home.reloaded", c.homeSections.length > 0)
      // Rail Home with lyrics open only closes the lyrics: the
      // mood and the loaded sections stay exactly as they were.
      // A second tap then teleports as before.
      c.homeMoodParams = "chipx"
      c.setLyricsVisible(true)
      kv("home.lyricsOpenBeforeRailHome", c.lyricsVisible === true)
      win.activateNav("home")
      kv("home.lyricsClosedByRailHome", c.lyricsVisible === false)
      kv("home.paramsAfterLyricsClose", c.homeMoodParams)
      kv("home.sectionsKeptAfterLyricsClose",
        c.homeSections.length > 0)
      kv("home.paramsAfterRailHome", c.homeMoodParams)
      kv("home.sectionsKeptAfterRailHome", c.homeSections.length > 0)
      win.activateNav("home")
      kv("home.paramsAfterRailHome", c.homeMoodParams)
      kv("home.sectionsKeptAfterRailHome", c.homeSections.length > 0)
      root.waitFrames = 0
      root.phase = 23
      return
    }
    if (root.phase === 23) {
      root.waitFrames++
      if ((c.homeLoading || c.homeSections.length === 0)
          && root.waitFrames < 120) return
      kv("home.reloadedAfterTeleport", c.homeSections.length > 0)
      // Conventional paging keys drive the open page's scroller.
      const flick = win.pageLoaderItem?.item?.flickItem
      const maxY = flick !== null && flick !== undefined
        ? Math.max(0, flick.contentHeight - flick.height) : -1
      kv("keys.pageDownHandled", flick !== null && flick !== undefined
        && win._pageScrollKey(Qt.Key_PageDown) === true
        && flick.contentY === Math.min(maxY, flick.height))
      kv("keys.endHandled", win._pageScrollKey(Qt.Key_End) === true
        && flick.contentY === maxY)
      kv("keys.homeHandled", win._pageScrollKey(Qt.Key_Home) === true
        && flick.contentY === 0)
      // At rest the panel's hide strip (and its chevron) must
      // not render under the peek chevron in the same strip.
      const strips = []
      root.findAll(win.contentRoot, "queueHideStrip", strips)
      kv("queue.hideStripHiddenAtRest", strips.length > 0
        && strips[0].visible === false)
      kv("queue.hideWashFadesRight", strips.length > 0
        && strips[0].children.length > 0
        && strips[0].children[0].width === 144
        && strips[0].children[0].gradient !== undefined
        && strips[0].children[0].gradient.stops.length === 3)
      // An open context menu makes the page behind it inert.
      c.itemMenuRequested({ kind: "track", id: "dQw4w9WgXcQ",
        title: "T", artist: "A", artistId: "UCaaaaaaaaaaaaaaaaaaaa",
        actions: ["play", "copyLink"] }, [], win.pageLoaderItem, 10, 10)
      kv("menu.pageInertWhileOpen",
        win.pageLoaderItem.enabled === false)
      kv("menu.openPublished", ContextMenuState.anyOpen === true)
      // Unliking from the Liked page drops the row at once and
      // stays dropped across the broadcast until reload lands.
      c.likedPage = { sections: [{ items: [
        { kind: "track", id: "likeTrack1", title: "L" }] }] }
      c.page = "liked"
      c.setLiked("likeTrack1", false)
      kv("liked.unlikedLeavesList",
        !c.likedTracks.some(t => String(t?.id ?? "") === "likeTrack1"))
      c._onLibraryChanged({ command: "setLiked",
        scopes: ["library:liked"] })
      kv("liked.overrideKeptOnBroadcast",
        !c.likedTracks.some(t => String(t?.id ?? "") === "likeTrack1"))
      // Podcast/episode playback disables the lyrics pad.
      c.snapshot = Object.assign({}, c.snapshot, { track: {
        id: "ep000000001", title: "Ep", episodeId: "MPED1234567890" } })
      const lyricsBtn2 = root.named(win.playbackBarItem, "ytMusicLyricsButton")
      kv("lyrics.disabledForPodcast", lyricsBtn2 !== null
        && lyricsBtn2.actionable === false)
      // An empty queue auto-hides an expanded panel; tracks
      // arriving revives it (the persisted pref is untouched).
      // (Start from a non-empty queue so the transition fires.)
      c.snapshot = Object.assign({}, c.snapshot, { queueLength: 2 })
      c.settings = Object.assign({}, c.settings, { queuePanelShown: true })
      c.snapshot = Object.assign({}, c.snapshot, { queueLength: 0 })
      kv("queue.autoHiddenEmpty", win._queueAutoHidden === true
        && win.panelShown === false)
      const qbtn = root.named(win.playbackBarItem, "ytMusicQueueButton")
      kv("queue.buttonDisabledWhenEmpty", qbtn !== null
        && qbtn.actionable === false)
      c.snapshot = Object.assign({}, c.snapshot, { queueLength: 2 })
      kv("queue.autoShownBack", win._queueAutoHidden === false
        && win.panelShown === true)
      // Startup order: empty transition fires while the pref is
      // still off (settings not yet loaded), pref arrives after —
      // the panel must still stay hidden.
      c.settings = Object.assign({}, c.settings, { queuePanelShown: false })
      c.snapshot = Object.assign({}, c.snapshot, { queueLength: 0 })
      c.settings = Object.assign({}, c.settings, { queuePanelShown: true })
      kv("queue.autoHiddenOnLatePref", win.panelShown === false)
      win._fadeRefresh()
      kv("fade.refreshArmed", win._pendingPage === "__refresh__")
      done("")
    }
  }
}
