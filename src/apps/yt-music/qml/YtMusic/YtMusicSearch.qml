pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Core 1.0
import "YtMusicBrowse.js" as Browse

// Search, recent searches and suggestion state for YtMusicController.
//
// Ownership: this object is the single writer of recentSearches,
// searchQuery, searchType, searchItems, searchSections,
// searchContinuation, searchLoading, searchAppending, searchDone,
// _searchToken, _activeSearch, _activeSearchType, suggestQueries,
// suggestHistory, suggestItems and _suggestForQuery. The controller
// aliases these properties so SearchPage and the window bind to the
// same facts through one owner; search/browse IPC goes through
// controller._call, errors through controller._fail and RequestGate
// scopes through controller._gate / controller._gateOk.
//
// No shadowed ids: shared controller reads/writes are explicit on
// `controller`, and all settings writes go through controller.setSetting.
QtObject {
  id: search

  required property var controller

  // Recent searches (frontend-owned, persisted via the backend
  // recentSearches setting): newest first, deduped by query+type,
  // capped. Entries normalize to {q, t} (query + search type);
  // legacy plain strings read as type "all".
  readonly property var recentSearches: {
    const v = controller.settings.recentSearches
    if (!Array.isArray(v)) return []
    const out = []
    for (let i = 0; i < v.length; i++) {
      const entry = search._recentEntry(v[i])
      if (entry !== null) out.push(entry)
    }
    return out
  }
  // The recents page projects these as typed sections in chip
  // order (songs list, collection tiles,...), like All results.
  readonly property var recentSections: Browse.recentSections(
    search.recentSearches, controller.searchTypeList)

  function _recentEntry(value) {
    return Browse.recentEntry(value, controller._normalizeSearchType)
  }

  function _recordRecentSearch(query, type) {
    const next = Browse.recordRecent(search.recentSearches, query,
      type !== null && type !== undefined ? type : search.searchType,
      controller._normalizeSearchType)
    if (next !== null) controller.setSetting("recentSearches", next)
  }

  function removeRecentSearch(entry) {
    const next = Browse.removeRecent(search.recentSearches,
      entry !== null && entry !== undefined && typeof entry === "object"
        ? entry : String(entry ?? ""), controller._normalizeSearchType)
    if (next !== null) controller.setSetting("recentSearches", next)
  }

  // "All" clears everything; any other type clears only its own.
  function clearRecentSearches(type) {
    controller.setSetting("recentSearches", Browse.clearRecent(search.recentSearches, type))
  }

  // Recents as the page shows them for a chip: every type grouped
  // for "all", only that type's section otherwise (live binding).
  function recentSectionsFor(type) {
    return Browse.recentSectionsFor(search.recentSections, type)
  }

  function submitRecentSearch(entry) {
    const norm = search._recentEntry(
      entry !== null && entry !== undefined && typeof entry === "object"
        ? entry : String(entry ?? ""))
    if (norm === null) return
    search.setSearchType(norm.t)
    search.editSearchQuery(norm.q)
    search.runSearch(true)
  }

  // Search (paginated through the reply continuation)
  property string searchQuery: ""
  // One of all|songs|videos|artists|albums|playlists ("songs" is
  // the default); sent as browse arg `searchType` on every search.
  // Switching types re-runs through the same RequestGate scope, so
  // a stale reply can never land on the new type.
  property string searchType: "songs"
  property var searchItems: []
  // All-mode keeps the backend section structure (titles, more
  // targets, per-section item kinds) for the sectioned results
  // view; other modes leave it empty and use searchItems.
  property var searchSections: []
  property string searchContinuation: ""
  property bool searchLoading: false
  // Append (load-more) is NOT the initial loading flag: flipping
  // searchLoading swapped the whole results view to its skeleton
  // mid-scroll. Initial loads show the skeleton; appends keep the
  // loaded results on screen and only the footer button reacts.
  property bool searchAppending: false
  property bool searchDone: false
  property var _searchToken: null
  property string _activeSearch: ""
  property string _activeSearchType: "songs"

  function editSearchQuery(text) {
    search.searchQuery = String(text ?? "")
  }

  function _looksLikeMusicUri(query) {
    return Browse.looksLikeMusicUri(query)
  }

  // Enter in the field: the typed query is the final one.
  function submitSearch() {
    search.runSearch(true)
  }

  // Opening a result while on the search page commits the query
  // those results belong to (the last preview that landed), even
  // when the user never pressed Enter or picked a suggestion.
  function _recordActiveSearch() {
    if (controller.page !== "search") return
    const q = String(search._activeSearch ?? "").trim()
    if (q === "") return
    const t = controller._normalizeSearchType(search._activeSearchType)
    const front = search.recentSearches[0]
    if (front !== undefined && front.q === q && front.t === t) return
    search._recordRecentSearch(q, t)
  }

  function setSearchType(type) {
    const next = controller._normalizeSearchType(type)
    if (next === search.searchType) return
    search.searchType = next
    // Instant mode switch: drop the previous type's results now so
    // the new mode's skeleton fills the view while loading,
    // instead of rendering stale items in the new layout.
    search.searchItems = []
    search.searchSections = []
    search.searchContinuation = ""
    search.searchDone = false
    search.runSearch()
  }

  // Only committed searches enter the recents: typing previews
  // through the debounce keep commitRecent falsy, while Enter,
  // a picked suggestion/recent and opening a result (see
  // _recordActiveSearch) pass/record true. Intermediate queries
  // typed past mid-word never land in the history.
  function runSearch(commitRecent) {
    const query = search.searchQuery.trim()
    const uri = search._looksLikeMusicUri(query)
    const token = controller._gate("search")
    search._searchToken = token
    if (query === "" || uri) {
      RequestGate.invalidate(token)
      controller._call("cancelRead", { replaceKey: "search" }, null, function() { })
      search.searchItems = []
      search.searchSections = []
      search.searchContinuation = ""
      search.searchLoading = false
      search.searchAppending = false
      search.searchDone = false
      search._activeSearch = ""
      search._activeSearchType = controller._normalizeSearchType(search.searchType)
      if (uri && commitRecent === true) search.openUri(query)
      return
    }
    search._activeSearch = query
    search._activeSearchType = controller._normalizeSearchType(search.searchType)
    search.searchAppending = false
    search.searchLoading = true
    controller._call("browse", controller._browseArgs("search", "", query, "", search._activeSearchType),
      function(result) {
        if (!controller._gateOk(token)) return
        search.searchLoading = false
        search.searchDone = true
        search.searchItems = controller._trimFront(controller._flatten(controller._sections(result)),
          controller.searchResidentLimit)
        search.searchSections = search._activeSearchType === "all"
          ? controller._trimSections(controller._sections(result), controller.searchResidentLimit)
          : []
        if (commitRecent === true)
          search._recordRecentSearch(query, search._activeSearchType)
        search.searchContinuation = String(result.continuation ?? "")
      },
      function(error) {
        if (!controller._gateOk(token)) return
        search.searchLoading = false
        search.searchDone = true
        controller._fail(error)
      })
  }

  function loadMoreSearch() {
    if (search.searchLoading || search.searchAppending || !search.searchDone
        || search.searchContinuation === ""
        || search._searchToken === null || !controller._gateOk(search._searchToken))
      return
    const token = search._searchToken
    search.searchAppending = true
    controller._call("browse",
      controller._browseArgs("search", "", search._activeSearch, search.searchContinuation,
        search._activeSearchType),
      function(result) {
        if (!controller._gateOk(token)) return
        search.searchAppending = false
        search.searchItems = controller._trimFront(controller._dedupeAppend(search.searchItems,
          controller._flatten(controller._sections(result))), controller.searchResidentLimit)
        if (search._activeSearchType === "all")
          search.searchSections = controller._trimSections(
            search.searchSections.concat(controller._sections(result)),
            controller.searchResidentLimit)
        search.searchContinuation = String(result.continuation ?? "")
      },
      function(error) {
        if (!controller._gateOk(token)) return
        search.searchAppending = false
        controller._fail(error)
      })
  }

  function openUri(uri) {
    const token = controller._gate("uri")
    controller._call("resolveUri", { uri: uri }, function(target) {
      if (!controller._gateOk(token)) return
      if (target.kind === "home") controller.setPage("home")
      else if (target.kind === "track") controller.openPage(target)
      else controller.openItem(target)
    }, function(error) {
      if (controller._gateOk(token)) controller._fail(error)
    })
  }

  // --- search suggestions ------------------------------------------
  //
  // suggest{query} answers immediate candidates plus the signed-in
  // user's matching history (with per-entry feedback tokens the
  // dropdown's remove affordance replays verbatim).

  property var suggestQueries: []
  property var suggestHistory: []
  property var suggestItems: []
  property string _suggestForQuery: ""

  function requestSuggest(query) {
    const q = String(query ?? "").trim()
    const token = controller._gate("suggest")
    if (q === "" || search._looksLikeMusicUri(q)) {
      search.suggestQueries = []
      search.suggestHistory = []
      search.suggestItems = []
      search._suggestForQuery = ""
      return
    }
    search._suggestForQuery = q
    controller._call("suggest", { query: q }, function(result) {
      if (!controller._gateOk(token)) return
      search.suggestQueries = Array.isArray(result?.queries)
        ? result.queries : []
      search.suggestHistory = Array.isArray(result?.history)
        ? result.history : []
      search.suggestItems = Array.isArray(result?.items)
        ? result.items : []
    }, function() { })
  }

  function suggestionRemove(feedbackToken) {
    const tok = String(feedbackToken ?? "")
    if (tok === "") return
    controller._call("suggestionRemove", { feedbackToken: tok }, function() {
      search.suggestHistory = search.suggestHistory.filter(function(h) {
        return String(h?.feedbackToken ?? "") !== tok
      })
    }, function() { })
  }

  function submitSuggestion(query) {
    search.editSearchQuery(String(query ?? ""))
    search.runSearch(true)
  }
}
