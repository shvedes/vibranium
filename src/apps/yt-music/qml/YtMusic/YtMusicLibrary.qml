pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Core 1.0
import "YtMusicHidden.js" as Hidden
import "YtMusicLibrary.js" as Lib

// Library/history state projections, liked-songs page, sidebar
// playlists, locally played episodes and backend broadcast
// reconciliation for YtMusicController.
//
// Ownership: this object is the single writer of sidebarPlaylists,
// _optimisticPlaylistIds, _libSegs, _libSegStale, libraryAuthRequired,
// likedPage, likedLoading, _likedLoaded and _hiddenState/_hiddenApplied
// (the hidden overlay and applied-write marks). Account-write override
// maps are owned by YtMusicAccountWrites and referenced through the
// controller aliases. All shared controller facts are explicit on
// `controller`; no shadowed ids, no parallel state.
QtObject {
  id: library

  required property var controller

  // --- hidden overlay + applied-write marks ----------------------------------
  //
  // Account writes apply locally and mark themselves applied: the
  // matching libraryChanged broadcast is then reconciled (see
  // _onLibraryChanged) rather than ignored. Removals never replace
  // section arrays: delegates bind height/opacity to isItemHidden(item)
  // over these key sets, so only the target collapses and every other
  // delegate keeps its instance, model and scroll position.
  // Keys: "set:<setVideoId>" for playlist entries (identity is
  // the entry, not the song), "hist:<feedbackToken>" for history
  // rows (scoped to history items by the token itself), else
  // "<kind>:<id>". Artist hides live in their own id/name sets.
  property var _hiddenState: Hidden.emptyState()
  property var _hiddenApplied: []
  // Maintained alongside the sets so per-delegate isItemHidden
  // bindings on huge resident lists answer in one check.
  readonly property bool _hasHiddenItems: Hidden.hasHidden(library._hiddenState)

  function hiddenKeyFor(item) {
    return Hidden.hiddenKeyFor(item)
  }

  function isItemHidden(item) {
    return Hidden.isItemHidden(library._hiddenState, item)
  }

  function _hideKey(key) {
    const next = Hidden.hideKey(library._hiddenState, key)
    library._hiddenState = next.state
    return next.changed
  }

  function _unhideKey(key) {
    const next = Hidden.unhideKey(library._hiddenState, key)
    library._hiddenState = next.state
    return next.changed
  }

  function visibleItems(items) {
    return Hidden.visibleItems(library._hiddenState, items)
  }

  function allItemsHidden(items) {
    return Hidden.allItemsHidden(library._hiddenState, items)
  }

  function _markApplied(command, scopes) {
    const next = Hidden.markApplied(library._hiddenApplied, command, scopes)
    library._hiddenApplied = next.marks
    return next.mark
  }

  function _clearApplied(mark) {
    library._hiddenApplied = Hidden.clearApplied(library._hiddenApplied, mark)
  }

  function _consumeApplied(command, scopes) {
    const next = Hidden.consumeApplied(library._hiddenApplied, command, scopes)
    library._hiddenApplied = next.marks
    return next.consumed
  }

  function hideItemLocally(item) {
    library._hideKey(library.hiddenKeyFor(item))
  }

  function unhideItemLocally(item) {
    library._unhideKey(library.hiddenKeyFor(item))
  }

  function hideArtistLocally(artistId, artistName) {
    library._hiddenState = Hidden.hideArtist(
      library._hiddenState, artistId, artistName)
  }

  function unhideArtistLocally(artistId, artistName) {
    library._hiddenState = Hidden.unhideArtist(
      library._hiddenState, artistId, artistName)
  }

  function _playlistScopes(playlistId) {
    return Hidden.playlistScopes(
      Lib.barePlaylistId(playlistId))
  }

  // Account loss retires every account-scoped presentation fact:
  // library segments, liked page, hidden overlay and applied marks.
  function _clearForSignOut() {
    library._libSegs = ({})
    library.libraryAuthRequired = false
    library.likedPage = null
    library.likedLoading = false
    library._likedLoaded = false
    library._hiddenState = Hidden.emptyState()
    library._hiddenApplied = []
  }

  // --- warm own-playlists list ------------------------------------------------
  //
  // Replaced wholesale by every libraryPlaylists publication:
  // sidebar and add-to-playlist cascade both read this one fact.
  property var sidebarPlaylists: []
  // Ids inserted optimistically by createPlaylist. Any
  // publication that predates the create (cache read, stale warm
  // state, or a network fetch that raced server propagation)
  // must not wipe them; an id leaves the set only when a
  // publication actually contains it (or it is deleted/hidden).
  property var _optimisticPlaylistIds: []

  function requestLibraryPlaylists() {
    controller._call("libraryPlaylists", {}, function(result) {
      library._onLibraryPlaylists(result ?? ({}))
    }, function() { })
  }

  function _onLibraryPlaylists(payload) {
    const p = payload !== null && payload !== undefined
      && typeof payload === "object" ? payload : ({})
    const items = Array.isArray(p.items) ? p.items : []
    const published = items.filter(function(it) {
      return String(it?.kind ?? "") === "playlist"
        && String(it?.id ?? "").startsWith("VL")
        && !library.isItemHidden(it)
    })
    const merged = Lib.mergeOptimisticPlaylists(
      published, library.sidebarPlaylists, library._optimisticPlaylistIds,
      function(it) { return library.isItemHidden(it) })
    library._optimisticPlaylistIds = merged.remainingOptimistic
    library.sidebarPlaylists = merged.merged
  }

  // Membership fact for playlist surfaces: home/library shelf
  // items carry no inLibrary field, so "already in your library"
  // derives from the warm own-playlists list (the loaded library
  // segment as fallback). Owned and saved playlists alike.
  function playlistInLibrary(id) {
    const pid = String(id ?? "")
    if (pid === "") return false
    const warm = Array.isArray(library.sidebarPlaylists)
      ? library.sidebarPlaylists : []
    for (let i = 0; i < warm.length; i++) {
      if (String(warm[i]?.id ?? "") === pid) return true
    }
    const sections = library.librarySegSections("playlists")
    for (let s = 0; s < sections.length; s++) {
      const items = sections[s].items ?? []
      for (let i = 0; i < items.length; i++) {
        if (String(items[i]?.id ?? "") === pid) return true
      }
    }
    return false
  }

  // --- locally played episodes -----------------------------------------------
  //
  // Persisted through the playedEpisodes setting (capped at 500,
  // trimmed, deduped). Only the New Episodes segment and the open
  // VLRDPN detail page hide them; other pages keep the episode so
  // it can be marked unplayed.
  readonly property var playedEpisodes: Lib.normalizePlayedEpisodes(
    controller.settings.playedEpisodes, 500)

  function isEpisodeEntry(item) { return Lib.isEpisodeEntry(item) }
  function episodePlayedKey(item) { return Lib.episodePlayedKey(item) }
  function isEpisodePlayed(item) {
    return Lib.isEpisodePlayed(item, library.playedEpisodes)
  }
  function isNewEpisodesSource(item) {
    return Lib.isNewEpisodesSource(item, Lib.barePlaylistId)
  }
  function _withoutPlayedEpisodes(sections) {
    return Lib.withoutPlayedEpisodes(sections, function(it) {
      return library.isEpisodePlayed(it)
    })
  }
  function _withoutPlayedEpisodesPage(page) {
    return Lib.withoutPlayedEpisodesPage(page, function(it) {
      return library.isEpisodePlayed(it)
    })
  }

  function setEpisodePlayed(item, played) {
    const key = library.episodePlayedKey(item)
    if (key === "") return
    const want = played === true
    if (want === library.isEpisodePlayed(item)) return
    const next = Lib.setPlayedEpisodeKey(
      library.playedEpisodes, key, want, 500)
    controller.setSetting("playedEpisodes", next, function(result, error) {
      void result
      if (error !== null && error !== undefined) {
        controller._fail(error)
        return
      }
      if (!want) {
        controller.notify("Marked as unplayed", "check")
        return
      }
      controller.notifyApp("Marked as played", "check", "Undo", function() {
        library.setEpisodePlayed(item, false)
      })
    })
  }

  // --- library / history segments ---------------------------------------------
  //
  // Account pages over the same browse machinery, gated on the
  // verified session: loadLibrary issues NO request while signed
  // out. Replies land through the "library" RequestGate scope, so
  // segment switches supersede cleanly and never collide with the
  // browse/home/detail scopes.
  //
  // Per-segment state: every segment loads independently (own
  // RequestGate) into _libSegs[seg] = {page, loading}; the map is
  // replaced wholesale on every write so bindings re-evaluate.
  // The library page renders all segments as one dynamic page.
  property var _libSegs: ({})
  // Segments whose on-screen page was updated in place by an
  // applied write (or invalidated by an external one): the next
  // initial load re-browses them instead of serving the page.
  property var _libSegStale: ({})
  property bool libraryAuthRequired: false
  readonly property var _librarySegments: Lib.LIBRARY_SEGMENTS
  readonly property bool libraryLoading: Lib.libraryLoading(
    library._libSegs, library._librarySegments)
  readonly property bool libraryNeedsSignIn: !controller.accountAuthenticated
    || library.libraryAuthRequired
  readonly property bool libraryEmpty: !library.libraryLoading
    && Lib.libraryEmpty(library._libSegs, library._librarySegments)

  function _markLibSegStale(seg) {
    const s = String(seg ?? "")
    if (s === "" || library._libSegStale[s] === true) return
    const next = Object.assign({}, library._libSegStale)
    next[s] = true
    library._libSegStale = next
  }

  function _clearLibSegStale(seg) {
    const s = String(seg ?? "")
    if (library._libSegStale[s] !== true) return
    const next = Object.assign({}, library._libSegStale)
    delete next[s]
    library._libSegStale = next
  }

  function _setLibSeg(seg, patch) {
    const next = Object.assign({}, library._libSegs)
    next[seg] = Object.assign({}, next[seg] ?? {}, patch)
    library._libSegs = next
  }

  function librarySegPage(seg) {
    const e = library._libSegs[String(seg ?? "")]
    return e !== undefined && e.page ? e.page : null
  }

  function librarySegSections(seg) {
    const p = library.librarySegPage(seg)
    if (p === null || !Array.isArray(p.sections)) return []
    const sections = p.sections
    if (String(seg ?? "") !== "newEpisodes") return sections
    // Locally played episodes leave New Episodes only.
    return library._withoutPlayedEpisodes(sections)
  }

  function librarySegContinuation(seg) {
    const p = library.librarySegPage(seg)
    return p !== null ? String(p.continuation ?? "") : ""
  }

  function librarySegLoading(seg) {
    const e = library._libSegs[String(seg ?? "")]
    return e !== undefined && e.loading === true
  }

  function librarySegAppending(seg) {
    const e = library._libSegs[String(seg ?? "")]
    return e !== undefined && e.appending === true
  }

  function librarySegTitle(seg) {
    return Lib.segmentTitle(seg)
  }

  // Liked songs live on their own page/state (rail Liked tab);
  // Library segments are collections + history only.
  property var likedPage: null
  property bool likedLoading: false
  property bool _likedLoaded: false
  // Override-unliked tracks leave the list at once (the reset on
  // broadcast is deferred while this page's reload is pending —
  // see _onLibraryChanged), so the page responds instantly even
  // if the refetch races server propagation.
  readonly property var likedTracks: Lib.likedTracks(
    library.likedPage, controller._likedOverrides)

  function loadLiked() {
    if (!controller.accountAuthenticated) {
      library.likedPage = null
      library.likedLoading = false
      library._likedLoaded = false
      return
    }
    if (library.likedLoading || library._likedLoaded) return
    const token = controller._gate("library")
    library.likedLoading = true
    controller._call("browse", library._libraryArgs("liked", ""), function(result) {
      if (!controller._gateOk(token)) return
      library.likedLoading = false
      if (!controller.accountAuthenticated) {
        library.likedPage = null
        library._likedLoaded = false
        return
      }
      library.likedPage = result !== null && result !== undefined
        && typeof result === "object" ? result : ({})
      library._likedLoaded = true
      // Fresh page landed: backend truth replaces the deferred
      // override reset (see _onLibraryChanged).
      controller._likedOverrides = ({})
      controller._dislikedOverrides = ({})
    }, function(error) {
      if (!controller._gateOk(token)) return
      library.likedLoading = false
      library._likedLoaded = false
      if (error !== null && error !== undefined
          && String(error.code ?? "") === "authentication-required") return
      controller._fail(error)
    })
  }

  function playLiked() {
    const tracks = []
    const list = library.likedTracks
    for (let i = 0; i < list.length; i++) {
      if (controller._queueable(list[i])) tracks.push(list[i])
    }
    if (tracks.length === 0) return
    controller.playTracks(tracks, 0, { kind: "library", id: "liked" })
  }

  function _libraryArgs(segment, continuation) {
    // The Artists segment shows subscribed artists (the web Library
    // surface), not the track-corpus artists the backend's "artists"
    // sub names.
    const sub = segment === "artists" ? "subscriptions" : segment
    return segment === "history"
      ? controller._browseArgs("history", "", "", continuation)
      : controller._browseArgs("library", "", "", continuation, null, sub)
  }

  function loadLibraryAll() {
    if (!controller.accountAuthenticated) {
      library._libSegs = ({})
      library.libraryAuthRequired = false
      return
    }
    for (let i = 0; i < library._librarySegments.length; i++)
      library._loadLibrarySegment(library._librarySegments[i], "")
  }

  // Compat: page activation / auth-flip callers used to load the
  // one active segment; the dynamic page loads them all.
  function loadLibrary() { library.loadLibraryAll() }

  function _loadLibrarySegment(segment, continuation) {
    const seg = String(segment ?? "")
    if (!controller.accountAuthenticated) return
    const entry = library._libSegs[seg]
    const cont = String(continuation ?? "")
    if (cont === "") {
      if (entry !== undefined && entry.loading === true) return
      if (entry !== undefined && entry.page
          && library._libSegStale[seg] !== true) return
      // Stale page (applied/external write): re-browse now, keeping
      // the old page on screen until the reply lands (no skeleton).
      library._clearLibSegStale(seg)
    } else if (entry === undefined || !entry.page || entry.loading === true
        || entry.appending === true) {
      return
    }
    const token = controller._gate("lib-" + seg)
    // Initial loads raise `loading` (the segment skeleton); appends
    // raise `appending` instead, so paging never skeleton-swaps a
    // segment that is already on screen.
    library._setLibSeg(seg, cont === "" ? { loading: true } : { appending: true })
    library.libraryAuthRequired = false
    controller._call("browse", library._libraryArgs(seg, cont), function(result) {
      if (!controller._gateOk(token)) return
      if (!controller.accountAuthenticated) {
        library._setLibSeg(seg, { page: null, loading: false, appending: false })
        return
      }
      const reply = Object.assign({}, result ?? ({}))
      if (!Array.isArray(reply.sections)) reply.sections = []
      reply.sections = controller._trimSections(
        reply.sections, controller.detailResidentLimit)
      // Playlists segment only: a reload that raced creation
      // propagation can land without a just-created playlist —
      // keep the optimistic entries until a reply contains them.
      if (cont === "" && seg === "playlists"
          && library._optimisticPlaylistIds.length > 0) {
        const merged = Lib.applyOptimisticPlaylistsToReply(
          reply, library._optimisticPlaylistIds, library.sidebarPlaylists)
        reply.sections = merged.sections
        library._optimisticPlaylistIds = merged.remainingOptimistic
      }
      if (cont !== "") {
        const existing = library.librarySegPage(seg)
        if (existing !== null) {
          const appends = Object.assign({}, existing)
          appends.sections = controller._trimSections(
            (existing.sections ?? []).concat(reply.sections),
            controller.detailResidentLimit)
          appends.continuation = String(reply.continuation ?? "")
          library._setLibSeg(seg,
            { page: appends, loading: false, appending: false })
          return
        }
      }
      library._setLibSeg(seg, { page: reply, loading: false, appending: false })
    }, function(error) {
      if (!controller._gateOk(token)) return
      library._setLibSeg(seg, { loading: false, appending: false })
      if (cont === "") library._markLibSegStale(seg)
      if (error !== null && error !== undefined
          && String(error.code ?? "") === "authentication-required") {
        library._setLibSeg(seg, { page: null, appending: false })
        library.libraryAuthRequired = true
        return
      }
      controller._fail(error)
    })
  }

  function loadMoreLibrarySegment(segment) {
    const seg = String(segment ?? "")
    if (library.librarySegLoading(seg) || library.librarySegAppending(seg)
        || library.librarySegPage(seg) === null
        || library.librarySegContinuation(seg) === ""
        || !controller.accountAuthenticated)
      return
    library._loadLibrarySegment(seg, library.librarySegContinuation(seg))
  }

  // Rail Liked tab activation: dedicated liked-songs page, one
  // deduped browse (page creation joins the same in-flight load).
  function openLikedTab() {
    controller.setPage("liked")
    library.loadLiked()
  }

  // --- account session actions -----------------------------------------------
  //
  // The cookie rides the signIn call only: this function keeps no
  // reference to it in any property, settings, diagnostics, or log,
  // and neither callback captures it. Success is signalled by the
  // snapshot republishing (verifying -> signedIn), not by the
  // immediate reply, which only acknowledges acceptance.
  function signIn(cookie, onDone) {
    controller._call("signIn", { cookie: String(cookie ?? "") }, function(result) {
      controller.loadSettings()
      controller._settleDone(onDone, result ?? ({}), null)
    }, function(error) { controller._settleDone(onDone, null, error) })
  }

  function signOut(onDone) {
    controller._call("signOut", {}, function(result) {
      controller.loadSettings()
      controller._settleDone(onDone, result ?? ({}), null)
    }, function(error) { controller._settleDone(onDone, null, error) })
  }

  // --- broadcast reconciliation ----------------------------------------------
  //
  // Backend write broadcasts: drop session like overrides (the
  // backend is truth again). Own writes (applied marks, command +
  // scopes) are consumed so their mark retires, but reconciliation
  // is unified: open segments/home/liked re-browse behind their
  // existing pages (no skeleton on any of these paths) whether
  // the write was ours or external, with local in-place
  // application as the instant layer on top. The detail reload
  // alone stays skipped for consumed writes, whose local
  // application already landed there. A playlist delete scope
  // matching the open detail leaves that page instead of
  // re-browsing a deleted playlist (the broadcast can land
  // before the write's own reply).
  // Force fetch: drop presentation-side page copies, clear in-flight
  // load flags, and reload the visible surface from cache-less backend
  // reads. Library segments are marked stale so the next visit also
  // fetches fresh data.
  function _onForceFetch() {
    controller._cacheForgetAll()
    controller._likedOverrides = ({})
    controller._dislikedOverrides = ({})
    library._likedLoaded = false
    library.requestLibraryPlaylists()
    for (let i = 0; i < library._librarySegments.length; i++)
      library._markLibSegStale(library._librarySegments[i])
    RequestGate.invalidateScope("ytMusic", "explore")
    controller.explorePage = null
    controller.exploreLoading = false
    controller.homeLoaded = false
    if (controller.page === "home") {
      controller.homeLoading = false
      controller.homeAppending = false
      controller.loadHome()
    } else if (controller.page === "library") {
      library._libSegs = Lib.clearSegmentLoads(
        library._libSegs, library._librarySegments)
      for (let i = 0; i < library._librarySegments.length; i++)
        library._loadLibrarySegment(library._librarySegments[i], "")
    } else if (controller.page === "liked") {
      library.likedLoading = false
      library.loadLiked()
    } else if (controller.page === "search") {
      const query = controller.searchQuery.trim()
      if (query !== "" && !controller._looksLikeMusicUri(query)) {
        controller.searchLoading = false
        controller.searchAppending = false
        controller.runSearch(false)
      }
    } else if (controller.page === "explore") {
      controller.loadExplore()
    } else if (controller.page === "page") {
      if (controller.genericPageItem !== null) {
        controller.genericPageLoading = false
        controller.genericAppending = false
        controller._loadGenericPage(controller.genericPageItem, "")
      }
    } else if (controller.page === "podcast") {
      if (controller.podcastItem !== null) {
        controller.podcastLoading = false
        controller.podcastAppending = false
        controller.podcastContinuation = ""
        controller.loadPodcast(controller.podcastItem)
      }
    } else if (controller.page === "episode") {
      if (controller.episodeItem !== null) {
        controller.episodeLoading = false
        controller.loadEpisode(controller.episodeItem)
      }
    } else if (controller.page === "detail") {
      if (controller.detailItem !== null
          && ["album", "playlist", "artist"].includes(controller.detailItem.kind)) {
        controller.detailLoading = false
        controller.detailAppending = false
        controller.loadDetail(controller.detailItem)
      }
    } else if (controller.page === "local") {
      controller.localLoading = false
      controller.loadLocalLibrary()
    } else if (controller.page === "downloads") {
      controller.loadDownloads()
    }
  }

  function _onLibraryChanged(payload) {
    const p = payload !== null && payload !== undefined
      && typeof payload === "object" ? payload : ({})
    const scopes = Array.isArray(p.scopes) ? p.scopes : []
    const command = String(p.command ?? "")
    if (command === "forceFetch") {
      library._onForceFetch()
      return
    }
    // Backend is truth again — except a library:liked broadcast
    // landing on the open Liked page: keep the overrides until
    // that reload lands (loadLiked clears them on success), so
    // just-unliked rows don't flicker back while it is pending.
    if (!(scopes.indexOf("library:liked") >= 0 && controller.page === "liked")) {
      controller._likedOverrides = ({})
      controller._dislikedOverrides = ({})
    }
    // Own writes are consumed (their mark retires) but reconcile
    // exactly like external ones: local in-place application is
    // the instant layer, and the reload below is the backstop
    // that makes every open view converge on server truth
    // instead of depending on each write having applied locally
    // perfectly. The one exception is the detail reload further
    // down, skipped for consumed writes whose local application
    // already landed in place (append/remove/reorder/edit).
    const consumed = library._consumeApplied(command, scopes)
    if (scopes.indexOf("library:playlists") >= 0)
      library.requestLibraryPlaylists()
    if (scopes.indexOf("library:liked") >= 0) {
      library._likedLoaded = false
      if (controller.page === "liked") library.loadLiked()
    }
    const reloadedSegs = Lib.uniqueSegments(scopes)
    for (let i = 0; i < reloadedSegs.length; i++) {
      const seg = reloadedSegs[i]
      // Mark stale, then reload behind the existing page: the
      // stale flag lets _loadLibrarySegment past its cache guard
      // while the old sections stay on screen (no skeleton).
      library._markLibSegStale(seg)
      if (controller.page === "library")
        library._loadLibrarySegment(seg, "")
    }
    if (controller.page === "detail" && controller.detailItem !== null
        && controller.detailItem !== undefined) {
      const playlistScopeHit = Lib.detailPlaylistScopeHit(
        scopes, controller.detailItem.id, Lib.barePlaylistId)
      if (command === "playlistDelete" && playlistScopeHit) {
        controller._leaveDeletedPlaylist(controller.detailItem.id)
      } else if (!consumed
          && ["album", "playlist", "artist"].includes(controller.detailItem?.kind)) {
        controller.loadDetail(controller.detailItem)
      }
    }
    if (scopes.indexOf("home") >= 0) {
      controller.homeLoaded = false
      if (controller.page === "home") controller.loadHome()
    }
  }
}
