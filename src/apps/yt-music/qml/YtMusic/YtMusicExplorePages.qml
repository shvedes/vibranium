pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Core 1.0
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache
import "YtMusicPageLayout.js" as Layout

// Explore landing, track-list metadata and generic page state for
// YtMusicController.
//
// Ownership: this object is the single writer of explorePage,
// exploreLoading, trackListMetadata, _trackMetadata*,
// genericPageItem, genericPage, genericPageLoading, genericAppending,
// _pageStack and _pageReturnPage. External inputs are
// controller._call replies and controller._gate tokens; all shared
// controller reads/writes are explicit on `controller`.
QtObject {
  id: explorePages

  required property var controller

  // --- explore landing + generic pages ------------------------------------------
  //
  // browse{kind:"page", id/browseld, params?} pages (explore landing,
  // charts, new releases, moods, categories, see-all lists) over the
  // same gated browse machinery. The landing reply persists in
  // explorePage (loaded once, like home); generic pages stack for
  // back navigation: opening a page from a page pushes the current
  // one, closePage pops or returns to the originating tab.

  property var explorePage: null
  property bool exploreLoading: false
  property var trackListMetadata: ({})
  property var _trackMetadataQueue: []
  property var _trackMetadataPending: new Set()
  property var _trackMetadataResults: ({})
  property var _trackMetadataGate: null
  readonly property var exploreSections: explorePages.explorePage !== null
    && Array.isArray(explorePages.explorePage.sections) ? explorePages.explorePage.sections : []
  readonly property bool exploreLoaded: explorePages.explorePage !== null
  // True when the landing reply itself links the canonical targets
  // (section more, item ids, or titles); when false the explore page
  // shows its fallback shortcuts row instead of duplicating links.
  readonly property bool exploreLinksCanonical: Layout.exploreLinksCanonical(explorePages.exploreSections)

  function loadExplore() {
    if (explorePages.exploreLoading || explorePages.explorePage !== null) return
    const token = controller._gate("explore")
    explorePages.exploreLoading = true
    controller._call("browse", controller._browseArgs("page", "FEmusic_explore", "", ""),
      function(result) {
        if (!controller._gateOk(token)) return
        explorePages.exploreLoading = false
        const reply = Object.assign({}, result ?? ({}))
        if (!Array.isArray(reply.sections)) reply.sections = []
        reply.sections = controller._trimSections(reply.sections, controller.detailResidentLimit)
        explorePages.explorePage = reply
        explorePages._queueTrackListMetadata(reply.sections)
      },
      function(error) {
        if (!controller._gateOk(token)) return
        explorePages.exploreLoading = false
        controller._fail(error)
      })
  }

  // Fill missing Explore facts after the browse result is displayed.
  // The small shared queue also covers pages opened from Explore.
  function _queueTrackListMetadata(sections) {
    if (!controller.backendReady || controller.snapshot.providerMode !== "innertube") return
    for (const section of sections) {
      for (const track of section.items ?? []) {
        if (explorePages._trackMetadataQueue.length >= 16) break
        const id = String(track.id ?? "")
        if (track.kind !== "track" || !/^[a-zA-Z0-9_-]{11}$/.test(id)
            || (track.album && Number(track.year) > 0 && Number(track.durationSec) > 0)
            || Object.prototype.hasOwnProperty.call(explorePages.trackListMetadata, id)
            || Object.prototype.hasOwnProperty.call(explorePages._trackMetadataResults, id)
            || explorePages._trackMetadataPending.has(id) || explorePages._trackMetadataQueue.includes(id))
          continue
        explorePages._trackMetadataQueue.push(id)
      }
    }
    if (explorePages._trackMetadataGate === null)
      explorePages._trackMetadataGate = controller._gate("trackListMetadata")
    explorePages._pumpTrackListMetadata()
  }

  function _pumpTrackListMetadata() {
    while (explorePages._trackMetadataPending.size < 2 && explorePages._trackMetadataQueue.length > 0) {
      const id = explorePages._trackMetadataQueue.shift()
      const token = explorePages._trackMetadataGate
      explorePages._trackMetadataPending.add(id)
      controller._call("browse", { kind: "trackMetadata", browseId: id },
        function(reply) {
          explorePages._finishTrackListMetadata(token, id, reply?.track)
        },
        function(error) {
          if (!controller._gateOk(token)) return
          if (error?.code === "rate-limited") explorePages._trackMetadataQueue = []
          explorePages._finishTrackListMetadata(token, id, null)
        })
    }
  }

  function _finishTrackListMetadata(token, id, track) {
    if (!controller._gateOk(token)) return
    explorePages._trackMetadataPending.delete(id)
    explorePages._trackMetadataResults[id] = track?.id === id ? track : null
    if (explorePages._trackMetadataPending.size === 0 && explorePages._trackMetadataQueue.length === 0) {
      const updated = Object.assign({}, explorePages.trackListMetadata, explorePages._trackMetadataResults)
      const keys = Object.keys(updated)
      for (let i = 0; i < keys.length - 256; i++)
        delete updated[keys[i]]
      explorePages._trackMetadataResults = ({})
      explorePages.trackListMetadata = updated
    }
    explorePages._pumpTrackListMetadata()
  }


  property var genericPageItem: null
  property var genericPage: null
  // Initial-load flag only (the skeleton keys off it); appends use
  // genericAppending so paging keeps the loaded page on screen.
  property bool genericPageLoading: false
  property bool genericAppending: false
  property var _pageStack: []
  property string _pageReturnPage: "home"
  readonly property bool genericPageFromExplore: explorePages._pageReturnPage === "explore"
  readonly property bool genericPageIsNewEpisodes: controller.isNewEpisodesSource(explorePages.genericPageItem)
  readonly property var genericPageView: explorePages.genericPageIsNewEpisodes
    ? controller._withoutPlayedEpisodesPage(explorePages.genericPage) : explorePages.genericPage
  readonly property var genericPageSections: explorePages.genericPageView !== null
    && Array.isArray(explorePages.genericPageView.sections) ? explorePages.genericPageView.sections : []
  readonly property var genericPageTracks: controller._flattenKind(
    explorePages.genericPageSections, "track")
  readonly property string genericPageTitle: explorePages.genericPage !== null
    && String(explorePages.genericPage.title ?? "") !== ""
    ? String(explorePages.genericPage.title)
    : (explorePages.genericPageItem !== null
      ? String(explorePages.genericPageItem.title ?? "") : "")
  readonly property string genericPageContinuation: explorePages.genericPage !== null
    ? String(explorePages.genericPage.continuation ?? "") : ""

  function _pageArgs(item, continuation) {
    // track pages ride the generic page machinery with their
    // own browse kind (browse{kind:"track", id:<videoId>}); page
    // continuations keep carrying params verbatim.
    const pkind = String(item.kind ?? "page") === "track" ? "track" : "page"
    const args = controller._browseArgs(pkind, String(item.id ?? ""), "", continuation)
    if (pkind === "page") {
      const params = String(item.params ?? "")
      if (params !== "") args.params = params
    }
    return args
  }

  function openPage(item) {
    if (item === null || item === undefined) return
    const id = String(item.id ?? "")
    if (id === "") return
    const target = {
      kind: String(item.kind ?? "page") === "track" ? "track" : "page",
      id: id,
      params: String(item.params ?? ""),
      title: String(item.title ?? "")
    }
    if (controller.page === "page" && explorePages.genericPageItem !== null
        && explorePages.genericPageItem.id !== id) {
      explorePages._pageStack = explorePages._pageStack.concat([explorePages.genericPageItem])
    } else if (controller.page !== "page") {
      explorePages._pageReturnPage = controller.page
    }
    explorePages.genericPageItem = target
    controller.setPage("page")
    explorePages._loadGenericPage(target, "")
  }

  function closePage() {
    RequestGate.invalidateScope("ytMusic", "page")
    explorePages.genericPageLoading = false
    explorePages.genericAppending = false
    controller._call("cancelRead", { replaceKey: "page" }, null, function() { })
    if (explorePages._pageStack.length > 0) {
      const previous = explorePages._pageStack[explorePages._pageStack.length - 1]
      explorePages._pageStack = explorePages._pageStack.slice(0, explorePages._pageStack.length - 1)
      explorePages.genericPageItem = previous
      explorePages._loadGenericPage(previous, "")
      return
    }
    controller.setPage(explorePages._pageReturnPage !== "" ? explorePages._pageReturnPage : "home")
  }

  function _loadGenericPage(item, continuation) {
    const token = controller._gate("page")
    const key = controller._genericKey(item)
    const hit = continuation === "" ? BoundedCache.get(controller._browsePageCache, key) : undefined
    if (continuation === "") {
      explorePages.genericAppending = false
      if (hit !== undefined) {
        // Warm open (see loadDetail): cached page now, silent
        // revalidation below, skeleton only on a true first fetch.
        explorePages.genericPage = hit
        explorePages.genericPageLoading = false
      } else {
        explorePages.genericPage = null
        explorePages.genericPageLoading = true
      }
    } else {
      explorePages.genericAppending = true
    }
    controller._call("browse", explorePages._pageArgs(item, continuation), function(result) {
      if (!controller._gateOk(token)) return
      explorePages.genericPageLoading = false
      explorePages.genericAppending = false
      const reply = Object.assign({}, result ?? ({}))
      if (!Array.isArray(reply.sections)) reply.sections = []
      reply.sections = controller._trimSections(reply.sections, controller.detailResidentLimit)
      controller._browseReplyReceived()
      if (continuation !== "" && explorePages.genericPage !== null) {
        const merged = Object.assign({}, explorePages.genericPage)
        merged.sections = controller._trimSections(
          (explorePages.genericPage.sections ?? []).concat(reply.sections),
          controller.detailResidentLimit)
        merged.continuation = String(reply.continuation ?? "")
        explorePages.genericPage = merged
        controller._cachePage(key, merged)
      } else {
        const unchanged = hit !== undefined
          && JSON.stringify(hit) === JSON.stringify(reply)
        controller._cachePage(key, unchanged ? hit : reply)
        // Identical revalidation keeps the warm page object (no
        // delegate rebuild); a changed page swaps in whole, once.
        if (!unchanged && explorePages.genericPageItem !== null
            && controller._genericKey(explorePages.genericPageItem) === key)
          explorePages.genericPage = reply
      }
      if (explorePages.genericPageFromExplore)
        explorePages._queueTrackListMetadata(reply.sections)
    }, function(error) {
      if (!controller._gateOk(token)) return
      explorePages.genericPageLoading = false
      explorePages.genericAppending = false
      if (hit === undefined) controller._fail(error)
    })
  }

  function loadMoreGenericPage() {
    if (explorePages.genericPageLoading || explorePages.genericAppending
        || explorePages.genericPage === null
        || explorePages.genericPageContinuation === "" || explorePages.genericPageItem === null)
      return
    explorePages._loadGenericPage(explorePages.genericPageItem, explorePages.genericPageContinuation)
  }
}
