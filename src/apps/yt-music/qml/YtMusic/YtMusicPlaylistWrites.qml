pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Core 1.0
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache
import "YtMusicLibrary.js" as Lib

// Owned-playlist row edits, history removal, playlist deletion,
// in-place detail projections and playlist suggestions for
// YtMusicController.
//
// Ownership: this object is the single writer of
// pendingPlaylistDelete and suggestions* state. Shared write-busy,
// error, hidden-key and applied-write state is owned by
// YtMusicAccountWrites / YtMusicLibrary and referenced through
// controller aliases; no shadowed ids, no parallel state.
QtObject {
  id: playlistWrites

  required property var controller

  function _publishDetail(detail) {
    controller.detail = detail
    if (controller.detailItem !== null && controller.detailItem !== undefined)
      controller._cachePage(controller._detailKey(controller.detailItem), detail)
  }

  function _forgetDetailCache(item) {
    BoundedCache.remove(controller._browsePageCache, controller._detailKey(item))
  }

  // Hide the playlist entry named by setVideoId in place (the
  // section arrays keep their items and delegates; the row's own
  // delegate collapses) and decrement a known trackCount. The
  // detail object is republished only for the count, so section
  // objects keep their identity. Returns true when newly hidden.
  function _removeDetailTrack(item) {
    if (item === null || item === undefined) return false
    if (!controller._hideKey(controller.hiddenKeyFor(item))) return false
    if (controller.detail !== null && controller.detail !== undefined
        && controller.detail.info !== null && controller.detail.info !== undefined
        && typeof controller.detail.info === "object"
        && Number(controller.detail.info.trackCount ?? 0) > 0) {
      const info = Object.assign({}, controller.detail.info,
        { trackCount: Number(controller.detail.info.trackCount) - 1 })
      playlistWrites._publishDetail(Object.assign({}, controller.detail, { info: info }))
    }
    return true
  }

  function _addedSetIdFor(result, videoId) {
    const added = result !== null && result !== undefined
      && typeof result === "object" ? result.added : null
    if (added === null || added === undefined
        || typeof added.length !== "number") return ""
    const vid = String(videoId ?? "")
    for (let i = 0; i < added.length; i++) {
      if (vid === "" || String(added[i]?.videoId ?? "") === vid)
        return String(added[i]?.setVideoId ?? "")
    }
    return ""
  }

  function _findTrackById(trackId) {
    const tid = String(trackId ?? "")
    if (tid === "") return null
    const lists = [controller.detailTracks, controller.suggestionsItems,
      controller.searchItems, controller._flatten(controller.homeSections)]
    for (let l = 0; l < lists.length; l++) {
      const list = lists[l] ?? []
      for (let i = 0; i < list.length; i++) {
        if (String(list[i]?.id ?? "") === tid) return list[i]
      }
    }
    return null
  }

  // Append a just-added track to the open playlist page: only the
  // section receiving it gets a new items array, the entry carries
  // the setVideoId the edit reply returned, and a known
  // trackCount increments. Not-open playlists update nothing.
  function _appendToOpenPlaylist(playlistId, trackItem, addedSetId) {
    if (controller.page !== "detail" || controller.detailItem === null
        || controller.detailItem === undefined
        || String(controller.detailItem.kind ?? "") !== "playlist"
        || Lib.barePlaylistId(controller.detailItem.id)
          !== Lib.barePlaylistId(playlistId)
        || controller.detail === null || controller.detail === undefined
        || trackItem === null || trackItem === undefined) return false
    const sections = controller.detail.sections ?? []
    const item = Object.assign({}, trackItem, { kind: "track" })
    if (String(addedSetId ?? "") !== "") {
      item.setVideoId = String(addedSetId)
      // Mirror the server annotation for a row of an owned
      // playlist: without it the menu's structural remove check
      // cannot see this locally appended row until a reload.
      const acts = Array.isArray(trackItem.actions)
        ? trackItem.actions.slice() : []
      if (acts.indexOf("removeFromPlaylist") < 0)
        acts.push("removeFromPlaylist")
      item.actions = acts
    }
    let nextSections
    if (sections.length === 0) {
      // Empty playlist: no shelf exists yet — the appended track
      // becomes the first section (the shape a one-track playlist
      // parses to), which also lifts the page's empty state.
      nextSections = [{ title: "", items: [item] }]
    } else {
      let idx = -1
      for (let s = 0; s < sections.length; s++) {
        const items = sections[s].items ?? []
        for (let i = 0; i < items.length; i++) {
          if (String(items[i]?.setVideoId ?? "") !== ""
              && String(items[i].setVideoId) === String(addedSetId ?? "")) {
            if (String(addedSetId ?? "") !== "") return false
          }
        }
        if (idx < 0 && items.some(function(it) {
          return String(it?.kind ?? "track") === "track"
        })) idx = s
      }
      if (idx < 0) idx = 0
      // Replace only the receiving section, in a NEW sections
      // array: mutating the published array in place leaves the
      // page's section Repeater holding the old section object,
      // so the appended row never renders. Section delegates
      // keep identity by index; only this section's track model
      // changes.
      nextSections = sections.slice()
      nextSections[idx] = Object.assign({}, sections[idx],
        { items: (sections[idx].items ?? []).concat([item]) })
    }
    const next = Object.assign({}, controller.detail, { sections: nextSections })
    if (controller.detail.info !== null && controller.detail.info !== undefined
        && typeof controller.detail.info === "object"
        && Number(controller.detail.info.trackCount ?? 0) > 0) {
      next.info = Object.assign({}, controller.detail.info,
        { trackCount: Number(controller.detail.info.trackCount) + 1 })
    }
    playlistWrites._publishDetail(next)
    return true
  }

  // Reorder the open detail page: take the setVideoId entry out and
  // reinsert it before beforeSetVideoId (or at the end when empty).
  function _reorderDetailTrack(setVideoId, beforeSetVideoId) {
    if (controller.detail === null || controller.detail === undefined) return false
    const movedId = String(setVideoId ?? "")
    const beforeId = String(beforeSetVideoId ?? "")
    if (movedId === "") return false
    const sections = controller.detail.sections ?? []
    for (let s = 0; s < sections.length; s++) {
      const items = (sections[s].items ?? []).slice()
      let from = -1
      for (let i = 0; i < items.length; i++) {
        if (String(items[i]?.setVideoId ?? "") === movedId) { from = i; break }
      }
      if (from < 0) continue
      const moved = items.splice(from, 1)[0]
      let to = items.length
      if (beforeId !== "") {
        for (let i = 0; i < items.length; i++) {
          if (String(items[i]?.setVideoId ?? "") === beforeId) { to = i; break }
        }
      }
      items.splice(to, 0, moved)
      const nextSections = sections.slice()
      nextSections[s] = Object.assign({}, sections[s], { items: items })
      playlistWrites._publishDetail(Object.assign({}, controller.detail,
        { sections: nextSections }))
      return true
    }
    return false
  }

  // Hide one history row by its feedback token (scoped to
  // history items: the key only matches items carrying that
  // token), leaving the segment's sections and delegates intact.
  function _removeHistoryTrack(item) {
    if (item === null || item === undefined) return false
    const token = String(item.feedbackToken ?? "")
    if (token !== "") return controller._hideKey("hist:" + token)
    return controller._hideKey(controller.hiddenKeyFor(item))
  }

  // Add one track to a playlist the user owns (the track menu's
  // Add to playlist cascade): playlistEdit add action, confirmed
  // state only like the other writes.
  function addTrackToPlaylist(playlistId, trackId, onDone) {
    const pid = String(playlistId ?? "")
    const tid = String(trackId ?? "")
    if (pid === "" || tid === "" || controller.librarySaveBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No playlist or track" })
      return
    }
    controller.librarySaveBusy = true
    controller.likeErrorText = ""
    const mark = controller._markApplied("playlistEdit",
      controller._playlistScopes(pid))
    controller._call("playlistEdit", { playlistId: pid, add: [tid] },
      function(result) {
        controller.librarySaveBusy = false
        controller.likeErrorText = ""
        const track = playlistWrites._findTrackById(tid)
        if (track !== null)
          playlistWrites._appendToOpenPlaylist(pid, track,
            playlistWrites._addedSetIdFor(result, tid))
        controller.notify("Added to playlist")
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        controller._clearApplied(mark)
        controller.librarySaveBusy = false
        controller.likeErrorText = controller._writeErrorText(
          "Couldn't add to playlist", error)
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // Remove one owned-playlist row: playlistEdit remove needs both
  // the video id and the entry's setVideoId. The row leaves the
  // open detail page on the confirmed reply.
  function removeTrackFromPlaylist(playlistId, item, onDone) {
    const pid = String(playlistId ?? "")
    const vid = item !== null && item !== undefined && typeof item === "object"
      ? String(item.id ?? "") : ""
    const setId = item !== null && item !== undefined && typeof item === "object"
      ? String(item.setVideoId ?? "") : ""
    if (pid === "" || vid === "" || setId === "" || controller.librarySaveBusy
        || !controller._snapshotActionAvailable("removeFromPlaylist")
        || (item !== null && item !== undefined && typeof item === "object"
            && item.actions !== null && item.actions !== undefined
            && typeof item.actions.length === "number"
            && !controller.hasItemAction(item, "removeFromPlaylist"))) {
      controller._settleDone(onDone, null, { code: "invalid-argument",
        message: "This track cannot be removed from the playlist" })
      return
    }
    controller.librarySaveBusy = true
    controller.likeErrorText = ""
    const mark = controller._markApplied("playlistEdit",
      controller._playlistScopes(pid))
    const settle = controller._settleWriteBusy(
      function(result) {
        playlistWrites._removeDetailTrack(item)
        controller.notify("Removed from playlist")
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        controller._clearApplied(mark)
        controller.likeErrorText = controller._writeErrorText(
          "Couldn't remove from playlist", error)
        if (typeof onDone === "function") onDone(null, error)
      })
    controller._call("playlistEdit", { playlistId: pid,
      remove: [{ videoId: vid, setVideoId: setId }] },
      settle.ok, settle.fail)
  }

  // Reorder one owned-playlist row on drop: playlistEdit move with
  // {setVideoId, beforeSetVideoId?} (omitted for the end). The local
  // order applies immediately; a refused move restores the page the
  // user dropped from and notices. moved/before may be track items
  // or bare setVideoId strings (before null/"" means the end).
  function movePlaylistTrack(playlistId, moved, before, onDone) {
    const pid = String(playlistId ?? "")
    const movedSetId = moved !== null && moved !== undefined
        && typeof moved === "object" ? String(moved.setVideoId ?? "")
      : String(moved ?? "")
    const beforeSetId = before === null || before === undefined || before === ""
      ? "" : (typeof before === "object" ? String(before.setVideoId ?? "")
        : String(before))
    if (pid === "" || movedSetId === "" || controller.librarySaveBusy
        || (beforeSetId !== "" && beforeSetId === movedSetId)
        || !controller._snapshotActionAvailable("editPlaylist")
        || playlistWrites.detailInfoForMove() !== true) {
      controller._settleDone(onDone, null, { code: "invalid-argument",
        message: "This track cannot be moved" })
      return
    }
    const previous = controller.detail
    const onThisPage = controller.page === "detail"
      && controller.detailItem !== null && controller.detailItem !== undefined
      && Lib.barePlaylistId(controller.detailItem.id) === Lib.barePlaylistId(pid)
    const applied = onThisPage
      && playlistWrites._reorderDetailTrack(movedSetId, beforeSetId)
    controller.librarySaveBusy = true
    controller.likeErrorText = ""
    const move = { setVideoId: movedSetId }
    if (beforeSetId !== "" && beforeSetId !== movedSetId)
      move.beforeSetVideoId = beforeSetId
    const mark = controller._markApplied("playlistEdit",
      controller._playlistScopes(pid))
    const settle = controller._settleWriteBusy(
      function(result) {
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        controller._clearApplied(mark)
        if (applied && previous !== null && previous !== undefined
            && controller.page === "detail" && controller.detailItem !== null
            && Lib.barePlaylistId(controller.detailItem.id)
              === Lib.barePlaylistId(pid))
          playlistWrites._publishDetail(previous)
        const text = controller._writeErrorText("Couldn't move track", error)
        controller.likeErrorText = text
        controller.notify(text)
        if (typeof onDone === "function") onDone(null, error)
      })
    controller._call("playlistEdit", { playlistId: pid, move: move },
      settle.ok, settle.fail)
  }

  // True unless the open detail page is a playlist that is not
  // editable (then a move is never offered). No detail page open
  // (a direct call) does not block on this structural fact.
  function detailInfoForMove() {
    if (controller.page !== "detail" || controller.detailItem === null
        || controller.detailItem === undefined
        || String(controller.detailItem.kind ?? "") !== "playlist") return true
    const info = controller.detail !== null && controller.detail.info !== null
        && controller.detail.info !== undefined && typeof controller.detail.info === "object"
      ? controller.detail.info : ({})
    return info.editable === true
  }

  // Pending context-menu playlist deletion: the modal confirm
  // dialog (DeletePlaylistDialog) binds to this {id, title};
  // null when closed. Requesting gates exactly like the menu
  // entry (canDeletePlaylist in BrowseItemMenu): owned playlist
  // shape (auto playlists excluded) + the deletePlaylist action
  // structurally offered and snapshot-available.
  property var pendingPlaylistDelete: null

  function requestDeletePlaylist(item) {
    if (item === null || item === undefined || controller.librarySaveBusy) return
    const id = String(item.id ?? "")
    if (String(item.kind ?? "") !== "playlist"
        || id === "VLLM" || id === "VLRDPN"
        || !(id.startsWith("VLPL") || id.startsWith("PL"))
        || !controller._snapshotActionAvailable("deletePlaylist")
        || !controller.hasItemAction(item, "deletePlaylist")) return
    playlistWrites.pendingPlaylistDelete = { id: id, title: String(item.title ?? "") }
  }

  function dismissDeletePlaylist() {
    playlistWrites.pendingPlaylistDelete = null
  }

  // Delete an owned playlist: playlistDelete. On success the open
  // page for it is left (the detail stack pops/returns) and its
  // cache entry forgotten; the libraryChanged scopes refresh the
  // sidebar/library lists.
  function deletePlaylist(playlistId, onDone) {
    const pid = String(playlistId ?? "")
    if (pid === "" || pid === "LM" || Lib.barePlaylistId(pid) === "LM"
        || controller.librarySaveBusy
        || !controller._snapshotActionAvailable("deletePlaylist")) {
      controller._settleDone(onDone, null, { code: "invalid-argument",
        message: "This playlist cannot be deleted" })
      return
    }
    controller.librarySaveBusy = true
    controller.likeErrorText = ""
    const mark = controller._markApplied("playlistDelete",
      controller._playlistScopes(pid))
    const settle = controller._settleWriteBusy(
      function(result) {
        playlistWrites._leaveDeletedPlaylist(pid)
        controller.notify("Playlist deleted")
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        controller._clearApplied(mark)
        controller.likeErrorText = controller._writeErrorText(
          "Couldn't delete playlist", error)
        if (typeof onDone === "function") onDone(null, error)
      })
    controller._call("playlistDelete", { playlistId: pid }, settle.ok, settle.fail)
  }

  function _leaveDeletedPlaylist(playlistId) {
    const pid = String(playlistId ?? "")
    // Hide in place first: the Library segment (and any warm
    // list) keeps showing its cached page until the next visit
    // re-browses, and a broadcast landing after that page is
    // already open must not leave the deleted entry visible.
    controller._hideKey("playlist:" + pid)
    controller._hideKey("playlist:VL" + Lib.barePlaylistId(pid))
    const bare = Lib.barePlaylistId(pid)
    controller._optimisticPlaylistIds = controller._optimisticPlaylistIds.filter(
      function(oid) {
        return String(oid ?? "") !== pid
          && String(oid ?? "") !== "VL" + bare
      })
    if (controller.detailItem !== null && controller.detailItem !== undefined
        && Lib.barePlaylistId(controller.detailItem.id) === bare)
      playlistWrites._forgetDetailCache(controller.detailItem)
    if (controller.page === "detail" && controller.detailItem !== null
        && controller.detailItem !== undefined
        && Lib.barePlaylistId(controller.detailItem.id) === bare)
      controller.closeDetail()
  }

  // Remove one history row: historyRemove replays the item's own
  // feedbackToken. The row leaves the history segment on success.
  function removeTrackFromHistory(item, onDone) {
    const token = item !== null && item !== undefined
        && typeof item === "object" ? String(item.feedbackToken ?? "") : ""
    if (token === "" || controller.librarySaveBusy
        || !controller._snapshotActionAvailable("removeFromHistory")
        || (item !== null && item.actions !== null && item.actions !== undefined
            && typeof item.actions.length === "number"
            && !controller.hasItemAction(item, "removeFromHistory"))) {
      controller._settleDone(onDone, null, { code: "invalid-argument",
        message: "This track cannot be removed from history" })
      return
    }
    controller.librarySaveBusy = true
    controller.likeErrorText = ""
    const mark = controller._markApplied("historyRemove", ["history"])
    const settle = controller._settleWriteBusy(
      function(result) {
        playlistWrites._removeHistoryTrack(item)
        controller.notify("Removed from history")
        if (typeof onDone === "function") onDone(result, null)
      }, function(error) {
        controller._clearApplied(mark)
        controller.likeErrorText = controller._writeErrorText(
          "Couldn't remove from history", error)
        if (typeof onDone === "function") onDone(null, error)
      })
    controller._call("historyRemove", { feedbackTokens: [token] },
      settle.ok, settle.fail)
  }

  // --- playlist suggestions (owned playlists) ----------------------
  //
  // The suggestions batch under an owned playlist: browse
  // playlistSuggestions; the reply's continuation is a refresh
  // token (re-browse for a new batch), info.playlistId is the bare
  // id addSuggestion targets. Adding a row drops it locally; the
  // libraryChanged broadcast re-browses the open detail page.

  property var suggestionsItems: []
  property string suggestionsContinuation: ""
  property string suggestionsPlaylistId: ""
  property string suggestionsForId: ""
  property bool suggestionsLoading: false

  function clearSuggestions() {
    playlistWrites.suggestionsItems = []
    playlistWrites.suggestionsContinuation = ""
    playlistWrites.suggestionsPlaylistId = ""
    playlistWrites.suggestionsForId = ""
  }

  function loadSuggestions(item) {
    if (item === null || item === undefined) return
    const bid = String(item.id ?? "")
    if (bid === "" || playlistWrites.suggestionsForId === bid) return
    playlistWrites.suggestionsForId = bid
    playlistWrites._loadSuggestionsBatch(bid, "")
  }

  function refreshSuggestions() {
    if (playlistWrites.suggestionsForId === "" || playlistWrites.suggestionsLoading) return
    playlistWrites._loadSuggestionsBatch(playlistWrites.suggestionsForId,
      playlistWrites.suggestionsContinuation)
  }

  function _loadSuggestionsBatch(browseId, continuation) {
    const token = controller._gate("suggestions")
    playlistWrites.suggestionsLoading = true
    controller._call("browse",
      controller._browseArgs("playlistSuggestions", browseId, "", continuation),
      function(result) {
        if (!controller._gateOk(token)) return
        playlistWrites.suggestionsLoading = false
        const items = []
        const sections = controller._sections(result)
        for (let s = 0; s < sections.length; s++) {
          const secItems = sections[s].items ?? []
          for (let i = 0; i < secItems.length; i++) {
            if (String(secItems[i].kind ?? "track") === "track")
              items.push(secItems[i])
          }
        }
        playlistWrites.suggestionsItems = items
        playlistWrites.suggestionsContinuation = String(result?.continuation ?? "")
        playlistWrites.suggestionsPlaylistId =
          String(result?.info?.playlistId ?? "")
      }, function(error) {
        if (!controller._gateOk(token)) return
        playlistWrites.suggestionsLoading = false
        if (error.code !== "superseded") controller._fail(error)
      })
  }

  function addSuggestion(track) {
    if (track === null || track === undefined || controller.librarySaveBusy
        || playlistWrites.suggestionsPlaylistId === "") return
    const tid = String(track.id ?? "")
    if (tid === "") return
    controller.librarySaveBusy = true
    controller.likeErrorText = ""
    const mark = controller._markApplied("playlistEdit",
      controller._playlistScopes(playlistWrites.suggestionsPlaylistId))
    controller._call("playlistEdit",
      { playlistId: playlistWrites.suggestionsPlaylistId, add: [tid] },
      function(result) {
        controller.librarySaveBusy = false
        controller.likeErrorText = ""
        const setId = playlistWrites._addedSetIdFor(result, tid)
        const appended = playlistWrites._appendToOpenPlaylist(
          playlistWrites.suggestionsPlaylistId, track, setId)
        // Drop the suggestion row: in place by hidden key when
        // the append carried a setVideoId (the appended row's
        // identity differs from the suggestion's, so the key
        // cannot hide it too); otherwise by array filter — with
        // no setVideoId the key would match the appended row.
        if (appended && setId !== "")
          controller._hideKey(controller.hiddenKeyFor(track))
        else
          playlistWrites.suggestionsItems = playlistWrites.suggestionsItems.filter(
            function(it) { return String(it?.id ?? "") !== tid })
        controller.notify("Added to playlist")
      }, function(error) {
        controller._clearApplied(mark)
        controller.librarySaveBusy = false
        controller.likeErrorText = controller._writeErrorText(
          "Couldn't add to playlist", error)
      })
  }
}
