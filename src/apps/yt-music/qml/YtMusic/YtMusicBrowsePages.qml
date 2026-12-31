pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Core 1.0
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache
import "YtMusicPageLayout.js" as Layout

// Home, detail, podcast and episode browse-page state for
// YtMusicController, plus the shared bounded browse-page cache and
// collection playback acknowledgement.
//
// Ownership: this object is the single writer of home*,
// detail* / _detail* / contextArtistId, podcast* / episode*,
// _albumDisc* / _currentAlbumDiscs, collectionLoading,
// _acknowledgedPlay and the browse-page cache. The controller aliases
// these properties so HomePage, DetailPage, PodcastPage, EpisodePage
// and session restore bind to the same facts through one owner.
//
// No shadowed ids: shared controller reads/writes are explicit on
// `controller`, all IPC goes through controller._call, errors through
// controller._fail and RequestGate scopes through controller._gate.
QtObject {
  id: pages

  required property var controller

  // Detail (artist / album / playlist)
  property var detailItem: null
  property var detail: null
  // Initial-load flag only: the page skeleton keys off it. Append
  // (load-more) uses detailAppending so paging never swaps the
  // loaded page out for its skeleton mid-scroll.
  property bool detailLoading: false
  property bool detailAppending: false

  // Share one budget across detail and generic browse pages. A small
  // recently visited page can reopen immediately during revalidation;
  // the backend disk cache handles older and oversized pages.
  property var _browsePageCache: BoundedCache.create(12, 1200)
  property int _browseRepliesSinceTrim: 0

  property Timer reclaimTimer: Timer {
    interval: 2500
    onTriggered: {
      if (pages.detailLoading || pages.detailAppending
          || controller.genericPageLoading || controller.genericAppending) return
      pages._browseRepliesSinceTrim = 0
      controller.backend?.reclaimMemory()
    }
  }

  function _browseReplyReceived() {
    if (++pages._browseRepliesSinceTrim >= 4) pages.reclaimTimer.restart()
  }

  function _detailKey(item) {
    return "detail|" + String(item !== null && item !== undefined
        ? (item.kind ?? "playlist") : "playlist") + "|"
      + String(item !== null && item !== undefined ? (item.id ?? "") : "")
  }

  function _cachePage(key, page) {
    if (page === null || page === undefined) return
    let weight = 1
    for (const section of page.sections ?? [])
      weight += 1 + (section.items?.length ?? 0)
    BoundedCache.put(pages._browsePageCache, key, page, weight)
  }

  function _cacheForgetAll() {
    BoundedCache.clear(pages._browsePageCache)
  }

  // Home (paginated: the backend returns home in pages of
  // shelves; `homeContinuation` scopes to kind+params, so appends
  // must send it back with the same homeMoodParams they came from)
  property var homeSections: []
  property string homeTitle: ""
  property bool homeLoading: false
  property bool homeLoaded: false
  property string homeContinuation: ""
  // A page beyond the first is in flight (the first-page skeleton
  // belongs to homeLoading alone) / the last page failed and the
  // footer offers a retry (never a page-level error for appends).
  property bool homeAppending: false
  property bool homePageFailed: false
  // Render model for HomePage, kept in sync incrementally: a
  // pure append to homeSections appends to the model, so existing
  // section delegates keep their identity and the scroll position
  // is untouched; any wholesale replacement resets the model.
  property ListModel homeSectionModel: ListModel {}
  property var _homeSectionsRendered: []

  function _syncHomeSectionModel() {
    const sync = Layout.syncHomeSections(pages.homeSections, pages._homeSectionsRendered)
    if (!sync.appendOnly) pages.homeSectionModel.clear()
    for (let i = sync.from; i < sync.sections.length; i++)
      pages.homeSectionModel.append({ section: sync.sections[i] })
    pages._homeSectionsRendered = sync.rendered
  }

  onHomeSectionsChanged: pages._syncHomeSectionModel()

  // Mood chips of the current home reply (info.chips); tapping one
  // re-browses home with its params (deselectParams to leave it).
  property var homeInfo: ({})
  property string homeMoodParams: ""

  function tapHomeChip(chip) {
    if (chip === null || chip === undefined) return
    const tapped = Layout.tappedHomeChips(pages.homeInfo, chip)
    pages.homeMoodParams = tapped.params
    // The selection flips locally now; the sections themselves
    // fade out in HomePage (like tab switches) and clear at fade
    // zero if this load is still in flight — see
    // _clearHomeSectionsForSwitch.
    pages.homeInfo = tapped.info
    pages.homeContinuation = ""
    pages.loadHome()
  }

  // HomePage's fade-out landing edge: drop the outgoing sections
  // for the skeleton. Only called while a switch load is still
  // in flight, so a reply that already replaced them stands.
  function _clearHomeSectionsForSwitch() {
    pages.homeSections = []
  }

  function loadHome() {
    const token = controller._gate("home")
    pages.homeLoading = true
    pages.homeAppending = false
    pages.homePageFailed = false
    pages.homeContinuation = ""
    const args = controller._browseArgs("home", "", "", "")
    if (pages.homeMoodParams !== "") args.params = pages.homeMoodParams
    controller._call("browse", args,
      function(result) {
        if (!controller._gateOk(token)) return
        pages.homeLoading = false
        pages.homeLoaded = true
        pages.homeTitle = String(result.title ?? "")
        pages.homeInfo = result.info !== null && result.info !== undefined
          && typeof result.info === "object" ? result.info : ({})
        pages.homeSections = controller._sections(result)
        pages.homeContinuation = String(result.continuation ?? "")
      },
      function(error) {
        if (!controller._gateOk(token)) return
        pages.homeLoading = false
        controller._fail(error)
      })
  }

  // Next home page, appended (never replacing): same RequestGate
  // scope as loadHome, so a chip change or reload retires an
  // in-flight page. One append in flight at a time; a failure
  // keeps the continuation for the footer's retry.
  function loadMoreHome() {
    if (pages.homeLoading || pages.homeAppending
        || pages.homeContinuation === "") return
    const token = controller._gate("home")
    const continuation = pages.homeContinuation
    pages.homeAppending = true
    pages.homePageFailed = false
    const args = controller._browseArgs("home", "", "", continuation)
    if (pages.homeMoodParams !== "") args.params = pages.homeMoodParams
    controller._call("browse", args,
      function(result) {
        if (!controller._gateOk(token)) return
        pages.homeAppending = false
        pages.homeSections = pages.homeSections.concat(controller._sections(result))
        pages.homeContinuation = String(result.continuation ?? "")
      },
      function(error) {
        void error
        if (!controller._gateOk(token)) return
        pages.homeAppending = false
        pages.homePageFailed = true
      })
  }


  property string _detailReturnPage: "home"
  // Detail-to-detail navigation stack (Artist -> Album ->...):
  // Back pops the previous detail instead of jumping straight to
  // the tab the FIRST detail was opened from.
  property var _detailStack: []
  // The artist whose page frames the current detail stack, when
  // any: the open artist page itself, or an album reached through
  // one (the stack's nearest artist entry). Lists suppress their
  // stacked artist line for this artist (it would only repeat the
  // page framing).
  readonly property string contextArtistId: {
    if (controller.page !== "detail" || pages.detailItem === null
        || pages.detailItem === undefined) return ""
    if (String(pages.detailItem.kind ?? "") === "artist")
      return String(pages.detailItem.id ?? "")
    if (String(pages.detailItem.kind ?? "") === "album") {
      for (let i = pages._detailStack.length - 1; i >= 0; i--) {
        if (String(pages._detailStack[i].kind ?? "") === "artist")
          return String(pages._detailStack[i].id ?? "")
      }
    }
    return ""
  }
  // Disc layouts per album (albumDiscs): browseId -> per-disc track
  // counts ([13, 13]); [] when the backend found no confident layout.
  // YouTube Music itself has no disc numbers (backend album_discs.h).
  property var _albumDiscLayouts: BoundedCache.create(64)
  property var _albumDiscRequests: new Set()
  property var _currentAlbumDiscs: null
  readonly property var detailDiscLayout: {
    if (pages.detail === null || pages.detailItem === null
        || String(pages.detailItem.kind ?? "") !== "album") return []
    return pages._currentAlbumDiscs?.browseId === pages.detailItem.id
      ? pages._currentAlbumDiscs.discs : []
  }
  // The open detail with disc facts applied: album tracks carry
  // discNumber and a per-disc trackNumber, so rows, playback and
  // download tags all see the same numbering. The New Episodes
  // playlist also hides locally played episodes here, like the
  // library segment.
  readonly property bool detailIsNewEpisodes: controller.isNewEpisodesSource(pages.detailItem)
  readonly property var detailView: {
    const view = Layout.withDiscs(pages.detail, pages.detailDiscLayout)
    if (!pages.detailIsNewEpisodes || view === null || view === undefined
        || !Array.isArray(view.sections)) return view
    return controller._withoutPlayedEpisodesPage(view)
  }
  onDetailChanged: pages._requestAlbumDiscs()

  function _requestAlbumDiscs() {
    if (pages.detail === null || pages.detailItem === null
        || String(pages.detailItem.kind ?? "") !== "album") return
    const browseId = String(pages.detailItem.id ?? "")
    const title = String(pages.detail.title ?? "")
    const artist = String(pages.detail.info?.artist ?? "")
    if (!browseId.startsWith("MPRE") || title === "" || artist === ""
        || String(pages.detail.continuation ?? "") !== "") return
    const trackCount = Layout.countAlbumTracks(pages.detail)
    if (trackCount < 2) return
    const key = browseId + "|" + trackCount
    const hit = BoundedCache.get(pages._albumDiscLayouts, key)
    if (hit !== undefined) {
      pages._currentAlbumDiscs = hit
      return
    }
    if (pages._albumDiscRequests.has(key)) return
    pages._albumDiscRequests.add(key)
    controller._call("albumDiscs", { browseId: browseId, title: title, artist: artist,
                               trackCount: trackCount },
      function(result) {
        pages._albumDiscRequests.delete(key)
        // A transient failure leaves the album eligible for a later lookup.
        if (result.transient === true) return
        const layout = { browseId: browseId,
          discs: Array.isArray(result.discs) ? result.discs : [] }
        BoundedCache.put(pages._albumDiscLayouts, key, layout)
        if (String(pages.detailItem?.id ?? "") === browseId)
          pages._currentAlbumDiscs = layout
      }, function() {
        pages._albumDiscRequests.delete(key)
      })
  }

  readonly property var detailTracks: controller._flattenKind(
    pages.detailView !== null ? (pages.detailView.sections ?? []) : [], "track")
  // Sections in backend order, titles intact: the detail page
  // renders each section where the backend put it (heading when
  // titled, its own tracks as rows, its own cards as a flow).
  readonly property var detailSections: pages.detailView !== null
    && Array.isArray(pages.detailView.sections) ? pages.detailView.sections : []
  readonly property string detailTitle: pages.detail !== null && String(pages.detail.title ?? "") !== ""
    ? String(pages.detail.title)
    : (pages.detailItem !== null ? String(pages.detailItem.title ?? "") : "")
  readonly property string detailContinuation: pages.detail !== null
    ? String(pages.detail.continuation ?? "") : ""

  function _pushDetailStack(item) {
    const cur = controller.page === "detail" ? pages.detailItem
      : controller.page === "podcast" ? pages.podcastItem
      : controller.page === "episode" ? pages.episodeItem : null
    if (cur !== null && cur !== undefined
        && String(cur.id ?? "") !== String(item.id ?? "")) {
      const entry = controller._sessionEntry(cur)
      if (entry !== null) {
        // The live back stack also supplies the detail header before
        // the refreshed page arrives.
        entry.artworkUrl = String(cur.artworkUrl ?? "")
        entry.subtitle = String(cur.subtitle ?? "")
        pages._detailStack = pages._detailStack.concat([entry])
      }
    } else if (cur === null || cur === undefined) {
      pages._detailReturnPage = controller.page
      pages._detailStack = []
    }
  }

  // Resolve an unlinked byline name (search rows link only the
  // primary artist; featuring credits arrive as plain text) to
  // its artist page by an artists search, exact-name first.
  function openArtistByName(name) {
    const query = String(name ?? "").trim()
    if (query === "") return
    const token = controller._gate("artistLookup")
    controller._call("browse",
      controller._browseArgs("search", "", query, "", "artists"),
      function(result) {
        if (!controller._gateOk(token)) return
        const items = controller._flatten(controller._sections(result))
        const found = items.find(function(it) {
          return String(it?.kind ?? "") === "artist"
            && String(it?.title ?? it?.artist ?? "")
              .trim().toLowerCase() === query.toLowerCase()
        }) ?? items.find(function(it) {
          return String(it?.kind ?? "") === "artist"
        })
        if (found !== null && found !== undefined) pages.openItem(found)
        else controller.notify("Artist not found")
      }, function(error) {
        if (!controller._gateOk(token)) return
        if (error.code !== "superseded") controller._fail(error)
      })
  }

  function openItem(item) {
    if (item === null || item === undefined) return
    controller._recordActiveSearch()
    // Id shape wins over the declared kind: an MPSP id carried as
    // an "artist" credit (episode tracks credit the show that
    // way) is a podcast page, an MPED id an episode page — never
    // the generic detail page those ids render empty on.
    const idStr = String(item.id ?? "")
    if (idStr.startsWith("MPSP") && String(item.kind ?? "") !== "podcast") {
      pages.openItem(Object.assign({}, item, { kind: "podcast" }))
      return
    }
    if (idStr.startsWith("MPED") && String(item.kind ?? "") !== "episode") {
      pages.openItem(Object.assign({}, item, { kind: "episode" }))
      return
    }
    const kind = String(item.kind ?? "track")
    if (kind === "page") {
      controller.openPage(item)
      return
    }
    if (kind === "track") {
      controller.playTracks([item], 0)
      return
    }
    if (kind === "radio") {
      controller.startRadio(item)
      return
    }
    if (kind === "playlist" && String(item.id ?? "").startsWith("RD")) {
      controller.startRadio(item)
      return
    }
    if (kind === "podcast") {
      pages._pushDetailStack(item)
      pages.podcastItem = item
      controller.setPage("podcast")
      pages.loadPodcast(item)
      return
    }
    if (kind === "episode") {
      pages._pushDetailStack(item)
      pages.episodeItem = item
      controller.setPage("episode")
      pages.loadEpisode(item)
      return
    }
    pages._pushDetailStack(item)
    pages.detailItem = item
    controller.setPage("detail")
    pages.loadDetail(item)
  }

  function loadDetail(item) {
    const token = controller._gate("detail")
    const key = pages._detailKey(item)
    const hit = BoundedCache.get(pages._browsePageCache, key)
    pages.detailAppending = false
    if (hit !== undefined) {
      // Warm open: show the cached page right away (no skeleton)
      // and revalidate silently below.
      pages.detail = hit
      pages.detailLoading = false
    } else {
      pages.detail = null
      pages.detailLoading = true
    }
    controller._call("browse",
      controller._browseArgs(String(item.kind ?? "playlist"), String(item.id ?? ""), "", ""),
      function(result) {
        if (!controller._gateOk(token)) return
        pages.detailLoading = false
        const reply = Object.assign({}, result ?? ({}))
        if (String(reply.title ?? "") === "")
          reply.title = String(item.title ?? "")
        if (!Array.isArray(reply.sections)) reply.sections = []
        reply.sections = controller._trimSections(reply.sections, controller.detailResidentLimit)
        pages._browseReplyReceived()
        const unchanged = hit !== undefined
          && JSON.stringify(hit) === JSON.stringify(reply)
        pages._cachePage(key, unchanged ? hit : reply)
        // Identical revalidation: keep the page object the user is
        // already looking at - no delegate rebuild, no reflow.
        if (!unchanged && pages.detailItem !== null
            && pages._detailKey(pages.detailItem) === key)
          pages.detail = reply
      },
      function(error) {
        if (!controller._gateOk(token)) return
        pages.detailLoading = false
        // A failed silent revalidation must not banner over a page
        // that is already on screen from cache.
        if (hit === undefined) controller._fail(error)
      })
  }

  function loadMoreDetail() {
    if (pages.detailLoading || pages.detailAppending || pages.detail === null
        || pages.detailContinuation === "" || pages.detailItem === null)
      return
    const token = controller._gate("detail")
    const item = pages.detailItem
    pages.detailAppending = true
    controller._call("browse",
      controller._browseArgs(String(item.kind ?? "playlist"), String(item.id ?? ""), "",
        pages.detailContinuation),
      function(result) {
        if (!controller._gateOk(token)) return
        pages.detailAppending = false
        if (pages.detail === null) return
        const merged = Object.assign({}, pages.detail)
        merged.sections = controller._trimSections(
          (pages.detail.sections ?? []).concat(controller._sections(result)),
          controller.detailResidentLimit)
        merged.continuation = String(result.continuation ?? "")
        pages._browseReplyReceived()
        pages.detail = merged
        // The cache now holds the merged page: a warm reopen shows
        // everything loaded so far, continuation included.
        pages._cachePage(pages._detailKey(item), merged)
      },
      function(error) {
        if (!controller._gateOk(token)) return
        pages.detailAppending = false
        controller._fail(error)
      })
  }

  function closeDetail() {
    RequestGate.invalidateScope("ytMusic", "detail")
    RequestGate.invalidateScope("ytMusic", "podcast")
    RequestGate.invalidateScope("ytMusic", "episode")
    pages.detailLoading = false
    pages.detailAppending = false
    pages.podcastLoading = false
    pages.podcastAppending = false
    pages.episodeLoading = false
    controller._call("cancelRead", { replaceKey: "detail" }, null, function() { })
    if (pages._detailStack.length > 0) {
      const prev = pages._detailStack[pages._detailStack.length - 1]
      pages._detailStack = pages._detailStack.slice(0, -1)
      const pk = String(prev.kind ?? "")
      if (pk === "podcast") {
        pages.podcastItem = prev
        controller.setPage("podcast")
        pages.loadPodcast(prev)
      } else if (pk === "episode") {
        pages.episodeItem = prev
        controller.setPage("episode")
        pages.loadEpisode(prev)
      } else {
        pages.detailItem = prev
        controller.setPage("detail")
        pages.loadDetail(prev)
      }
      return
    }
    pages._detailStack = []
    controller.setPage(pages._detailReturnPage !== "" ? pages._detailReturnPage : "home")
  }

  function closePodcast() { pages.closeDetail() }
  function closeEpisode() { pages.closeDetail() }


  // --- podcast show + episode pages -----------------------------------------

  property var podcastItem: null
  property var podcastReply: ({})
  property bool podcastLoading: false
  property bool podcastAppending: false
  property string podcastContinuation: ""
  readonly property var podcastInfo: pages.podcastReply.info ?? ({})
  readonly property var podcastEpisodes: Layout.podcastEpisodes(pages.podcastReply)

  function loadPodcast(item) {
    if (item === null || item === undefined) return
    const token = controller._gate("podcast")
    const id = String(item.podcastId ?? item.id ?? "")
    if (id === "") return
    const appending = pages.podcastReply !== null
      && pages.podcastItem !== null && pages.podcastItem !== undefined
      && String(pages.podcastItem.id ?? "") === id
      && pages.podcastContinuation !== ""
    if (appending) pages.podcastAppending = true
    else pages.podcastLoading = true
    const args = controller._browseArgs("podcast", id, "",
      appending ? pages.podcastContinuation : "")
    controller._call("browse", args, function(result) {
      if (!controller._gateOk(token)) return
      pages.podcastLoading = false
      pages.podcastAppending = false
      const reply = result !== null && result !== undefined
        && typeof result === "object" ? result : ({})
      pages.podcastContinuation = String(reply.continuation ?? "")
      if (appending) {
        const merged = Object.assign({}, pages.podcastReply)
        merged.sections = (pages.podcastReply.sections ?? [])
          .concat(controller._sections(reply))
        merged.continuation = pages.podcastContinuation
        pages.podcastReply = merged
      } else {
        pages.podcastReply = reply
      }
    }, function(error) {
      if (!controller._gateOk(token)) return
      pages.podcastLoading = false
      pages.podcastAppending = false
      if (error.code !== "superseded") controller._fail(error)
    })
  }

  function loadMorePodcast() {
    if (pages.podcastLoading || pages.podcastAppending
        || pages.podcastContinuation === "" || pages.podcastItem === null)
      return
    pages.loadPodcast(pages.podcastItem)
  }

  property var episodeItem: null
  property var episodeReply: ({})
  property bool episodeLoading: false
  readonly property var episodeInfo: pages.episodeReply.info ?? ({})
  readonly property var episodeTrack: pages.episodeInfo.track ?? null

  function loadEpisode(item) {
    if (item === null || item === undefined) return
    const token = controller._gate("episode")
    const id = String(item.episodeId ?? item.id ?? "")
    if (id === "") return
    pages.episodeLoading = true
    controller._call("browse", controller._browseArgs("episode", id, "", ""),
      function(result) {
        if (!controller._gateOk(token)) return
        pages.episodeLoading = false
        pages.episodeReply = result !== null && result !== undefined
          && typeof result === "object" ? result : ({})
      }, function(error) {
        if (!controller._gateOk(token)) return
        pages.episodeLoading = false
        controller._fail(error)
      })
  }


  property bool collectionLoading: false
  // A queue replacement can be acknowledged during the outgoing fade.
  // The next snapshot of that queue (or a newer one) takes over.
  property var _acknowledgedPlay: null

  function playActionUsed(kind, id) {
    const ack = pages._acknowledgedPlay
    const origin = ack !== null && ack.revision > Number(controller.snapshot.queueRevision ?? -1)
      ? ack : controller.snapshot.playOrigin
    return id !== "" && origin?.kind === kind && origin?.id === id
  }

  function _acceptPlayAction(kind, id, result) {
    const revision = Number(result?.queueRevision ?? -1)
    if (revision > Number(controller.snapshot.queueRevision ?? -1))
      pages._acknowledgedPlay = { kind: kind, id: id, revision: revision }
    pages.collectionLoading = false
  }

  function _failPlayAction(error) {
    pages.collectionLoading = false
    if (error.code !== "superseded") controller._fail(error)
  }

  function playPageCollection(kind, id) {
    if (!pages.playActionUsed(kind, id))
      controller.playCollectionItem({ kind: kind, id: id }, false)
  }

  function playDetail() {
    const item = pages.detailItem
    if (item !== null)
      pages.playPageCollection(String(item.kind ?? "playlist"), String(item.id ?? ""))
  }
}
