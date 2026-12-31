pragma ComponentBehavior: Bound

import QtQml

// Local-library navigation for YtMusicController.
//
// Ownership: this object is the single writer of localQuery, localPage,
// localSummary, localLoading and _localHistory. The controller aliases
// these properties and forwards `localLibraryChanged` events plus
// session restore/query helpers, so LocalLibraryPage and the session
// snapshot bind to the same facts through one owner.
//
// Lifecycle: IPC goes through controller._call and errors through
// controller._fail; the RequestGate for local reads lives on the
// controller and is reached through controller._gate/_gateOk.
QtObject {
  id: local

  required property var controller

  // --- Local library -----------------------------------------------------------

  property var localQuery: ({ view: "home" })
  property var localPage: null
  property var localSummary: ({})
  property bool localLoading: false
  property var _localHistory: []

  readonly property bool localCanGoBack: local._localHistory.length > 0
  readonly property var localInfo: local.localPage?.info ?? ({})

  function showLocalLibrary(view, args) {
    local._localHistory = []
    local._openLocalView(Object.assign({ view }, args ?? ({})))
  }

  function _openLocalView(query) {
    local.localQuery = query
    local.localPage = null
    local.loadLocalLibrary()
    controller.setPage("local")
  }

  function openLocalCollection(view, item) {
    const target = String((view === "album" ? item.localAlbumId : item.localArtistId) ?? item.id ?? "")
    if (target === "") return
    const previous = controller.page === "local" ? local.localQuery : { view: "home" }
    local._localHistory = local._localHistory.concat([previous])
    local._openLocalView({ view, target })
  }

  function backLocalLibrary() {
    if (!local.localCanGoBack) return
    const previous = local._localHistory[local._localHistory.length - 1]
    local._localHistory = local._localHistory.slice(0, -1)
    local._openLocalView(previous)
  }

  function loadLocalLibrary(offset) {
    const start = offset ?? 0
    const token = controller._gate("localLibrary")
    local.localLoading = true
    controller._call("localLibrary", Object.assign({}, local.localQuery, { offset: start, limit: 100 }),
      function(reply) {
        if (!controller._gateOk(token)) return
        local.localLoading = false
        if (start > 0 && local.localPage !== null) {
          const sections = (local.localPage.sections ?? []).slice()
          // Folder and search pages repeat their non-track sections on
          // every page. Only the track section uses the page offset.
          for (const section of reply.sections ?? []) {
            if (!(section.items ?? []).every(item => item.kind === "track")) continue
            const index = sections.findIndex(previous => previous.title === section.title)
            if (index < 0)
              sections.push(section)
            else
              sections[index] = Object.assign({}, section, {
                items: sections[index].items.concat(section.items)
              })
          }
          reply = Object.assign({}, reply, { sections })
        }
        local.localPage = reply
        local.localSummary = reply.info ?? ({})
      }, function(error) {
        if (!controller._gateOk(token)) return
        local.localLoading = false
        controller._fail(error)
      })
  }

  function rescanLocalLibrary() {
    controller._call("localRescan", {}, function(summary) { local.localSummary = summary }, null)
  }

  function deleteLocalTrack(trackId) {
    controller._call("localDelete", { trackId }, null, null)
  }

}
