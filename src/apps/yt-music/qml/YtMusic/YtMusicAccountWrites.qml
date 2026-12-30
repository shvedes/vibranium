pragma ComponentBehavior: Bound

import QtQml
import "YtMusicLibrary.js" as Lib

// Like/dislike and account-level write flows for YtMusicController:
// optimistic rating overrides, library/subscription/episode saves,
// playlist create/edit, recommendation feedback and credits dialog.
//
// Ownership: this object is the single writer of likeErrorText,
// likedBusy, librarySaveBusy, subscribeBusy, _likedOverrides,
// _dislikedOverrides, _artistTrackCounts and creditsReply/creditsOpen.
// Hidden-key and applied-write marks are owned by YtMusicLibrary;
// owned-playlist row edits and suggestions by
// YtMusicPlaylistWrites. All shared controller facts are explicit
// on `controller`; no shadowed ids.
QtObject {
  id: writes

  required property var controller

  // The last refused account write, same single above-bar surface as
  // settingsErrorText (the window banner takes whichever is set,
  // settings first). Cleared on the next attempt/success and on
  // track change; never also routed through notifyText.
  property string likeErrorText: ""
  property bool likedBusy: false
  property bool librarySaveBusy: false
  property bool subscribeBusy: false
  // Confirmed like toggles from this session, keyed by track id.
  // Browse annotations (item.liked) are the base state; an override
  // wins until the next libraryChanged reload refreshes from the
  // backend. Replaced wholesale on change so bindings re-evaluate.
  property var _likedOverrides: ({})
  property var _dislikedOverrides: ({})
  // Total songs per artist browse id, counted by the backend walk
  // and broadcast as artistTrackCount; -1 = unknown yet.
  property var _artistTrackCounts: ({})
  function artistTrackCount(browseId) {
    const v = writes._artistTrackCounts[String(browseId ?? "")]
    return v === undefined ? -1 : Number(v)
  }

  function _onArtistTrackCount(payload) {
    if (payload === null || payload === undefined) return
    const browseId = String(payload.browseId ?? "")
    const count = Number(payload.count ?? -1) || 0
    if (browseId === "" || count < 0) return
    const next = Object.assign({}, writes._artistTrackCounts)
    next[browseId] = count
    writes._artistTrackCounts = next
  }

  function _clearLikeError() {
    writes.likeErrorText = ""
  }

  function _writeErrorText(prefix, error) {
    const message = error !== null && error !== undefined
      && error.message ? String(error.message) : ""
    return message !== "" ? prefix + ": " + message : prefix
  }

  function _settleWriteBusy(onOk, onFail) {
    return {
      ok: function(result) {
        writes.librarySaveBusy = false
        writes.likeErrorText = ""
        onOk(result ?? ({}))
      },
      fail: function(error) {
        writes.librarySaveBusy = false
        onFail(error)
      }
    }
  }

  function trackLiked(item) {
    if (item === null || item === undefined) return false
    const id = String(item.id ?? "")
    if (id !== "" && writes._likedOverrides[id] !== undefined)
      return writes._likedOverrides[id] === true
    return item.liked === true
  }

  function _recordLiked(trackId, liked) {
    const next = Object.assign({}, writes._likedOverrides)
    next[String(trackId ?? "")] = liked === true
    writes._likedOverrides = next
  }

  function trackDisliked(item) {
    if (item === null || item === undefined) return false
    const id = String(item.id ?? "")
    if (id !== "" && writes._dislikedOverrides[id] !== undefined)
      return writes._dislikedOverrides[id] === true
    return item.disliked === true
  }

  function _recordDisliked(trackId, disliked) {
    const next = Object.assign({}, writes._dislikedOverrides)
    next[String(trackId ?? "")] = disliked === true
    writes._dislikedOverrides = next
  }

  // Undo one optimistic flip: restore the exact prior override
  // state (absent key included) for both axes.
  function _restoreLikeOverrides(trackId, prevLiked, prevDisliked) {
    const restored = Lib.restoreLikeOverrides(
      writes._likedOverrides, writes._dislikedOverrides,
      trackId, prevLiked, prevDisliked)
    writes._likedOverrides = restored.liked
    writes._dislikedOverrides = restored.disliked
  }

  // Like/unlike the current track in the signed-in library.
  // Optimistic: the override flips now (no spinner), the ok
  // reply confirms it, and a refusal (or a dropped connection
  // settling the call as failed) restores the prior override
  // state and surfaces through likeErrorText (the banner above
  // the player panel).
  function setLiked(trackId, liked, onDone) {
    const tid = String(trackId ?? "")
    if (tid === "" || writes.likedBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No track to like" })
      return
    }
    const prevLiked = writes._likedOverrides[tid]
    const prevDisliked = writes._dislikedOverrides[tid]
    writes.likedBusy = true
    writes.likeErrorText = ""
    writes._recordLiked(tid, liked === true)
    writes._recordDisliked(tid, false)
    controller._call("setLiked", { trackId: tid, liked: liked === true }, function(result) {
      writes.likedBusy = false
      writes.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      writes.likedBusy = false
      writes._restoreLikeOverrides(tid, prevLiked, prevDisliked)
      writes.likeErrorText = writes._writeErrorText("Couldn't save like", error)
      if (typeof onDone === "function") onDone(null, error)
    })
  }

  // Dislike (or clear a dislike) the current/identified track:
  // like{status:"dislike"|"none"}; a confirmed dislike also clears
  // the like locally (the snapshot republishes both states).
  function setDisliked(trackId, disliked, onDone) {
    const tid = String(trackId ?? "")
    if (tid === "" || writes.likedBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No track to dislike" })
      return
    }
    const prevLiked = writes._likedOverrides[tid]
    const prevDisliked = writes._dislikedOverrides[tid]
    writes.likedBusy = true
    writes.likeErrorText = ""
    writes._recordDisliked(tid, disliked === true)
    writes._recordLiked(tid, false)
    controller._call("like",
      { videoId: tid, status: disliked === true ? "dislike" : "none" },
      function(result) {
        writes.likedBusy = false
        writes.likeErrorText = ""
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        writes.likedBusy = false
        writes._restoreLikeOverrides(tid, prevLiked, prevDisliked)
        writes.likeErrorText = writes._writeErrorText("Couldn't save dislike", error)
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // Save/un-save a browse item (card menu): the target rides on
  // the item when the surface carries it (playlists, header-known
  // albums); plain album cards carry only their MPRE id, so the
  // audio-playlist target resolves through one detail browse
  // first (no navigation — the reply's info is all we read).
  function librarySaveForItem(item, saved, onDone) {
    if (item === null || item === undefined) {
      controller._settleDone(onDone, null,
        { code: "invalid-argument", message: "No item" })
      return
    }
    const target = String(item.libraryTarget ?? "")
    if (target !== "") {
      writes.librarySave(target, saved, onDone)
      return
    }
    const kind = String(item.kind ?? "")
    if (kind === "playlist") {
      const pid = String(item.id ?? "").replace(/^VL/, "")
      if (pid !== "" && pid !== "LM") {
        writes.librarySave(pid, saved, onDone)
        return
      }
    }
    if (kind === "album") {
      controller._call("browse",
        controller._browseArgs("album", String(item.id ?? ""), "", ""),
        function(result) {
          const t = String(result?.info?.libraryTarget ?? "")
          if (t === "") {
            controller._settleDone(onDone, null, { code: "provider-unavailable",
              message: "Could not resolve this album's library target" })
            return
          }
          writes.librarySave(t, saved, onDone)
        }, function(error) { controller._settleDone(onDone, null, error) })
      return
    }
    controller._settleDone(onDone, null,
      { code: "invalid-argument", message: "No library target" })
  }

  // Song library save/removal through the row's own feedback
  // tokens (the parser's libraryAdd/RemoveToken extras).
  function songLibrarySave(track, save, onDone) {
    if (track === null || track === undefined || writes.librarySaveBusy) {
      controller._settleDone(onDone, null,
        { code: "invalid-argument", message: "No song to save" })
      return
    }
    const token = String(save === true
      ? (track.libraryAddToken ?? "") : (track.libraryRemoveToken ?? ""))
    if (token === "") {
      controller._settleDone(onDone, null,
        { code: "invalid-argument", message: "No library token for this song" })
      return
    }
    writes.librarySaveBusy = true
    writes.likeErrorText = ""
    controller._call("songLibrarySave", { feedbackToken: token }, function(result) {
      writes.librarySaveBusy = false
      writes.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      writes.librarySaveBusy = false
      writes.likeErrorText = writes._writeErrorText(
        "Couldn't update library", error)
      if (typeof onDone === "function") onDone(null, error)
    })
  }

  // Account library write for the open playlist/album header:
  // librarySave{playlistId, saved} (album: info.libraryTarget).
  // Confirmed-state only: callers flip local state from onDone.
  function librarySave(playlistId, saved, onDone) {
    const pid = String(playlistId ?? "")
    if (pid === "" || writes.librarySaveBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No library target" })
      return
    }
    writes.librarySaveBusy = true
    writes.likeErrorText = ""
    controller._call("librarySave", { playlistId: pid, saved: saved === true },
      function(result) {
        writes.librarySaveBusy = false
        writes.likeErrorText = ""
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        writes.librarySaveBusy = false
        writes.likeErrorText = writes._writeErrorText(
          "Couldn't update library", error)
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // Artist subscribe/unsubscribe: subscribe{channelId,
  // subscribed, browseId?}. Confirmed-state only, like librarySave.
  function subscribe(channelId, subscribed, browseId, onDone) {
    const cid = String(channelId ?? "")
    if (cid === "" || writes.subscribeBusy) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No channel to subscribe to" })
      return
    }
    writes.subscribeBusy = true
    writes.likeErrorText = ""
    const args = { channelId: cid, subscribed: subscribed === true }
    if (String(browseId ?? "") !== "")
      args.browseId = String(browseId)
    controller._call("subscribe", args, function(result) {
      writes.subscribeBusy = false
      writes.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      writes.subscribeBusy = false
      writes.likeErrorText = writes._writeErrorText(
        "Couldn't update subscription", error)
      if (typeof onDone === "function") onDone(null, error)
    })
  }

  // Create a playlist (playlistCreate) for the Library
  // empty-state card; reloads the playlists segment on success.
  function createPlaylist(title, onDone) {
    const t = String(title ?? "").trim()
    if (t === "" || writes.librarySaveBusy
        || !controller._snapshotActionAvailable("createPlaylist")) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No playlist title" })
      return
    }
    writes.librarySaveBusy = true
    writes.likeErrorText = ""
    controller._call("playlistCreate", { title: t, privacy: "private" },
      function(result) {
        writes.librarySaveBusy = false
        writes.likeErrorText = ""
        // Optimistic inserts: the daemon's refresh/reload can
        // race server-side propagation and publish lists without
        // the new playlist (it then sticks until the next
        // refresh/restart). The create reply carries the new id;
        // publications merge it until one actually contains it.
        const newId = String(result?.browseId ?? "")
        if (newId !== "") {
          if (!controller.sidebarPlaylists.some(function(it) {
                return String(it?.id ?? "") === newId
              })) {
            controller.sidebarPlaylists = controller.sidebarPlaylists.concat(
              [{ kind: "playlist", id: newId, title: t }])
          }
          if (controller._optimisticPlaylistIds.indexOf(newId) < 0)
            controller._optimisticPlaylistIds =
              controller._optimisticPlaylistIds.concat([newId])
          const updated = Lib.insertOptimisticPlaylistInSeg(
            controller._libSegs["playlists"], newId, t)
          if (updated !== null)
            controller._setLibSeg("playlists", { page: updated })
        }
        controller.requestLibraryPlaylists()
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        writes.librarySaveBusy = false
        writes.likeErrorText = writes._writeErrorText(
          "Couldn't create playlist", error)
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  // Edit an owned playlist (playlistEdit): any of title,
  // description, privacy, and a local artwork file (uploaded by the backend
  // before the edit lands). Confirmed-state only, like the other
  // writes; the libraryChanged broadcast re-browses the open page.
  function editPlaylist(playlistId, fields, onDone) {
    const pid = String(playlistId ?? "")
    const f = fields !== null && fields !== undefined && typeof fields === "object"
      ? fields : ({})
    if (pid === "" || writes.librarySaveBusy
        || !controller._snapshotActionAvailable("editPlaylist")) {
      if (typeof onDone === "function")
        onDone(null, { code: "invalid-argument", message: "No playlist to edit" })
      return
    }
    const args = { playlistId: pid }
    if (f.title !== undefined) args.title = String(f.title)
    if (f.description !== undefined) args.description = String(f.description)
    if (f.privacy !== undefined) args.privacy = String(f.privacy)
    if (f.thumbnailPath !== undefined && String(f.thumbnailPath ?? "") !== "")
      args.thumbnailPath = String(f.thumbnailPath)
    writes.librarySaveBusy = true
    writes.likeErrorText = ""
    controller._call("playlistEdit", args, function(result) {
      writes.librarySaveBusy = false
      writes.likeErrorText = ""
      if (typeof onDone === "function") onDone(result ?? ({}), null)
    }, function(error) {
      writes.librarySaveBusy = false
      writes.likeErrorText = writes._writeErrorText(
        "Couldn't save playlist", error)
      if (typeof onDone === "function") onDone(null, error)
    })
  }

  // --- recommendation feedback: Not interested / Hide artist ---
  //
  // Confirmed-state like the other writes: the item is hidden in
  // place on success (the hidden overlay above — section arrays
  // and delegates untouched, only the target collapses) and the
  // notification strip offers Undo (the undo/unhide token);
  // undoing un-hides the same keys locally, no shelf reload.

  function _feedback(token, onDone) {
    const mark = controller._markApplied("recommendationFeedback", ["home"])
    controller._call("recommendationFeedback", { feedbackToken: token },
      function(result) {
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        controller._clearApplied(mark)
        if (typeof onDone === "function") onDone(null, error)
      })
  }

  function notInterested(item) {
    const token = String(item?.notInterestedToken ?? "")
    if (token === "") return
    writes._feedback(token, function(result, error) {
      void result
      if (error !== null && error !== undefined) {
        controller._fail(error)
        return
      }
      controller.hideItemLocally(item)
      const undoToken = String(item.notInterestedUndoToken ?? "")
      controller.notifyApp("We'll show you less like this", "info",
        undoToken !== "" ? "Undo" : "", function() {
          writes._feedback(undoToken, function(r2, e2) {
            void r2
            if (e2 === null || e2 === undefined)
              controller.unhideItemLocally(item)
          })
        })
    })
  }

  function hideArtist(item) {
    const hidden = item?.artistHidden === true
    const token = String(hidden
      ? (item?.unhideArtistToken ?? "") : (item?.hideArtistToken ?? ""))
    if (token === "") return
    const artistId = String(item?.artistId ?? item?.artists?.[0]?.id
      ?? (String(item?.kind ?? "") === "artist" ? item?.id : "") ?? "")
    const artistName = String(item?.artist
      ?? item?.artists?.[0]?.name ?? item?.title ?? "")
    writes._feedback(token, function(result, error) {
      void result
      if (error !== null && error !== undefined) {
        controller._fail(error)
        return
      }
      if (!hidden) {
        controller.hideArtistLocally(artistId, artistName)
        const unhideToken = String(item.unhideArtistToken ?? "")
        controller.notifyApp("You won't see this artist as much", "info",
          unhideToken !== "" ? "Undo" : "", function() {
            writes._feedback(unhideToken, function(r2, e2) {
              void r2
              if (e2 === null || e2 === undefined)
                controller.unhideArtistLocally(artistId, artistName)
            })
          })
      } else {
        controller.unhideArtistLocally(artistId, artistName)
      }
    })
  }

  // Credits dialog state (kind:"credits" browse).
  property var creditsReply: ({})
  property bool creditsOpen: false

  function viewCredits(item) {
    const cid = String(item?.creditsId ?? "")
    if (cid === "") return
    const token = controller._gate("credits")
    controller._call("browse", controller._browseArgs("credits", cid, "", ""),
      function(result) {
        if (!controller._gateOk(token)) return
        writes.creditsReply = result !== null && result !== undefined
          && typeof result === "object" ? result : ({})
        writes.creditsOpen = true
      }, function(error) {
        if (controller._gateOk(token)) controller._fail(error)
      })
  }

  function closeCredits() { writes.creditsOpen = false }

  // Episodes-for-later toggle (episodeSave); the episode page
  // keeps its local state flip from the confirmed reply.
  function saveEpisode(videoId, saved, onDone) {
    const vid = String(videoId ?? "")
    if (vid === "") {
      controller._settleDone(onDone, null,
        { code: "invalid-argument", message: "No episode to save" })
      return
    }
    const mark = controller._markApplied("episodeSave",
      ["playlist:VLSE", "library:episodes"])
    controller._call("episodeSave", { videoId: vid, saved: saved === true },
      function(result) {
        if (typeof onDone === "function") onDone(result ?? ({}), null)
      }, function(error) {
        controller._clearApplied(mark)
        if (typeof onDone === "function") onDone(null, error)
      })
  }
}
