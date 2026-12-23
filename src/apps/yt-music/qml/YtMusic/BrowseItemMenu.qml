pragma ComponentBehavior: Bound

import QtQuick
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0

// The browse context menu: dynamic per item kind, grouped with
// separators — playback (Play / queue writes / Shuffle) | related
// navigation (Start radio / Go to artist / credits / podcast /
// episode / local pages) | library (save-for-later / Add to
// library / Subscribe / Add to playlist) | share+download (Copy
// link / Download) | removals & feedback (remove… / Not
// interested / Hide artist / Delete playlist / Delete local).
// Structural applicability comes from the backend's
// per-item action list; entries whose action is currently
// unavailable (signed out, offline) stay visible but disabled
// with the reason as their tip, like the rest of the app. One
// predicate per entry decides both its enabled state here and
// its gate in run (available = the controller's action rule
// for annotated items, the same check widened by the entry's own
// derived structural fact for unannotated surfaces), so an
// enabled entry can never silently close the menu. The account
// row edits (removeFromPlaylist / removeFromHistory) have no
// derived fallback: they show exactly when hasItemAction holds.
Item {
  id: root

  required property YtMusicController controller

  property var item: null
  property var siblings: []
  property string confirmation: ""
  // Last copied share URL (probe-facing; the clipboard write is
  // fire-and-forget through the shell clipboard service).
  property string lastSharedUrl: ""
  readonly property bool opened: menu.open

  function close() { menu.close() }

  function structural(id) {
    if (root.item === null || root.controller === null) return false
    const actions = root.item.actions
    if (actions === null || actions === undefined
        || typeof actions.length !== "number") return false
    for (let i = 0; i < actions.length; i++) {
      if (String(actions[i] ?? "") === String(id)) return true
    }
    return false
  }

  function availableFor(forItem, id) {
    return forItem !== null && forItem !== undefined
      && root.controller !== null
      && root.controller.hasItemAction(forItem, id)
  }

  function available(id) { return root.availableFor(root.item, id) }

  function unavailableTip(id) {
    if (root.controller === null) return ""
    const action = root.controller.snapshot.actions?.[id]
    if (action?.available === true) return ""
    switch (String(action?.reason ?? "")) {
    case "sign-in-required": return root.controller.signInRequiredReason
    case "offline": return "Unavailable offline"
    case "playback-unavailable": return "Playback unavailable"
    case "downloads-unavailable": return "Downloads unavailable"
    default: return ""
    }
  }

  function entry(id, label, enabled, disabledTip, icon, iconColor) {
    return { id: id, label: label, icon: icon ?? "",
      iconColor: iconColor ?? "",
      enabled: enabled !== false,
      disabledTip: disabledTip ?? "" }
  }

  function artistTarget(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined) return null
    if (String(it.kind ?? "") === "artist" || root.isMix(it)) return null
    let id = String(it.artistId ?? "")
    let title = String(it.artist ?? "")
    if ((id === "" || title === "") && Array.isArray(it.artists)
        && it.artists.length > 0) {
      id = id || String(it.artists[0].id ?? "")
      title = title || String(it.artists[0].name ?? "")
    }
    return id !== "" ? { id: id, title: title } : null
  }

  function libraryTargetOf(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined) return ""
    const target = String(it.libraryTarget ?? "")
    if (target !== "") return target
    if (String(it.kind ?? "") === "playlist") {
      const id = String(it.id ?? "")
      return id.startsWith("VL") ? id.slice(2) : id
    }
    return ""
  }

  // The owned playlist a row belongs to: its own field when the
  // surface carries one, else the playlist detail page it is on
  // (the only surface that offers removeFromPlaylist/reorder).
  function playlistIdOf(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined) return ""
    const own = String(it.playlistId ?? "")
    if (own !== "") return own
    const c = root.controller
    if (c !== null && c.page === "detail" && c.detailItem !== null
        && c.detailItem !== undefined
        && String(c.detailItem.kind ?? "") === "playlist")
      return String(c.detailItem.id ?? "")
    return ""
  }

  // The one predicate for the remove-from-playlist entry, used
  // both to build it and to gate run: the action rule holds
  // for this item, and the write has both ids it needs.
  function canRemoveFromPlaylist(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined
        || String(it.setVideoId ?? "") === ""
        || root.playlistIdOf(it) === "") return false
    if (root.availableFor(it, "removeFromPlaylist")) return true
    // Derived fact for locally appended rows (suggestion adds
    // carry the suggestion item's actions until a reload
    // annotates them): editable playlist detail context + the
    // snapshot publishes the action.
    return root.controller?.snapshot.actions?.removeFromPlaylist?.available === true
      && root.controller.detailInfoForMove() === true
  }

  // The one predicate for the delete-playlist entry, used both
  // to build it and to gate run: a non-auto owned playlist
  // shape whose structural actions carry deletePlaylist (the
  // backend annotates library-page playlists) and the snapshot
  // publishes it available.
  function canDeletePlaylist(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined
        || String(it.kind ?? "") !== "playlist" || root.isMix(it))
      return false
    const id = String(it.id ?? "")
    // Owned playlists carry PL ids; saved catalog playlists
    // (VLOLAK…) are not deletable — they leave via Remove from
    // library instead.
    if (id === "VLLM" || id === "VLRDPN"
        || !(id.startsWith("VLPL") || id.startsWith("PL")))
      return false
    if (root.availableFor(it, "deletePlaylist")) return true
    // Derived fact for just-created optimistic items (no actions
    // annotated yet): PL-shaped, already in the own library
    // list, and the snapshot publishes deletePlaylist available.
    return root.controller?.snapshot.actions?.deletePlaylist?.available === true
      && root.inOwnPlaylists(it)
  }

  // Already in the user's library (owned or saved): the warm
  // playlist list first, the loaded library segment as fallback.
  // Home/library shelf items carry no inLibrary fact, so without
  // this their save entry offers "Add to library" for playlists
  // that are already there.
  function inOwnPlaylists(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined || root.controller === null)
      return false
    return root.controller.playlistInLibrary(String(it.id ?? ""))
  }

  // An owned (PL-id) playlist already in the library: no save
  // entry at all (delete covers it). Saved catalog playlists
  // (VLOLAK…) in the library get "Remove from library" instead.
  function ownedInLibrary(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined
        || String(it.kind ?? "") !== "playlist")
      return false
    const id = String(it.id ?? "")
    return (id.startsWith("VLPL") || id.startsWith("PL"))
      && root.inOwnPlaylists(it)
  }

  function canRemoveFromHistory(forItem) {
    const it = forItem ?? root.item
    return it !== null && it !== undefined
      && String(it.feedbackToken ?? "") !== ""
      && root.availableFor(it, "removeFromHistory")
  }

  // Known-empty queue (snapshot length 0): overwriting nothing
  // is meaningless, so the entry disables with the reason.
  function queueKnownEmpty() {
    return root.controller !== null
      && Number(root.controller.snapshot.queueLength ?? -1) === 0
  }

  function channelIdOf(forItem) {
    const it = forItem ?? root.item
    if (it === null || it === undefined
        || String(it.kind ?? "") !== "artist") return ""
    const valid = /^UC[A-Za-z0-9_-]{22}$/
    const channel = String(it.channelId ?? "")
    if (valid.test(channel)) return channel
    const id = String(it.id ?? "")
    return valid.test(id) ? id : ""
  }

  function isTrackPlayable(it) {
    if (String(it?.kind ?? "") !== "track") return false
    if (it.local === true) return true
    if (it.playable === false) return false
    return /^[A-Za-z0-9_-]{11}$/.test(String(it.id ?? ""))
  }

  function isCollectionPlayable(it) {
    const kind = String(it?.kind ?? "")
    const id = String(it?.id ?? "")
    return (kind === "album" && id.startsWith("MPRE"))
      || (kind === "playlist" && (id.startsWith("VL") || id.startsWith("RD")))
      || (kind === "radio" && id.startsWith("RD"))
  }

  // Radio mixes (RD seeds): playable through the radio browse, but
  // not collections — no download, no library save, no artist.
  function isMix(it) {
    const kind = String(it?.kind ?? "")
    const id = String(it?.id ?? "")
    return kind === "radio" || (kind === "playlist" && id.startsWith("RD"))
  }

  // Remote artist tiles play their top songs through the artist
  // collection browse and resolve their radio seed from the artist
  // header; local artists keep their local-only paths.
  function isPlayableArtist(it) {
    const item = it ?? root.item
    if (item === null || item === undefined
        || String(item.kind ?? "") !== "artist"
        || item.local === true) return false
    return String(item.id ?? "") !== ""
  }

  // A queue-panel row hands the menu its track plus the entry
  // marker: the entry is already queued, so queue-mutating entries
  // that would duplicate it are suppressed.
  function inQueueContext(it) {
    return String(it?._queueEntryId ?? "") !== ""
      || String(it?.entryId ?? "") !== "" && it?.track !== undefined
  }

  function queueEntryIdOf(it) {
    const marked = String(it?._queueEntryId ?? "")
    if (marked !== "") return marked
    return it?.track !== undefined ? String(it?.entryId ?? "") : ""
  }

  function isDownloaded(it) {
    if (it === null || it === undefined) return false
    if (root.controller !== null
        && root.controller.isTrackDownloaded(it)) return true
    return it.downloaded === true || it.local === true
  }

  function isCollectionDownloaded(it) {
    if (root.controller === null || it === undefined || it === null)
      return false
    if (typeof root.controller.collectionDownload !== "function")
      return false
    const coll = root.controller.collectionDownload(String(it.id ?? ""))
    return coll !== null && coll !== undefined
      && Number(coll.total ?? 0) > 0
      && coll.preparing !== true && coll.running !== true
      && Number(coll.finished ?? 0) >= Number(coll.total ?? 0)
  }

  // Structural lists win when present; item facts derive the same
  // applicability for surfaces without them (local library, older
  // cached pages), so a menu never collapses to a stray entry.
  function hasPlay(it) {
    return root.structural("play") || root.isTrackPlayable(it)
      || root.isCollectionPlayable(it) || root.isPlayableArtist(it)
  }

  function usable(id, derived) {
    if (root.available(id)) return true
    return derived === true
      && root.controller?.snapshot.actions?.[id]?.available === true
  }

  function shareUrlOf(it) {
    const url = String(it?.shareUrl ?? "")
    if (url !== "") return url
    const kind = String(it?.kind ?? "")
    const id = String(it?.id ?? "")
    if (id.length > 256) return ""
    const base = "https://music.youtube.com/"
    if (kind === "track" && /^[A-Za-z0-9_-]{11}$/.test(id))
      return base + "watch?v=" + id
    if (kind === "playlist" && id.startsWith("VL"))
      return base + "playlist?list=" + id.slice(2)
    if ((kind === "playlist" || kind === "radio") && id.startsWith("RD"))
      return base + "playlist?list=" + id
    if (kind === "album" && id.startsWith("MPRE"))
      return base + "browse/" + id
    if (kind === "artist" && id.startsWith("UC"))
      return base + "channel/" + id
    return ""
  }

  function onDetailOf(id) {
    const c = root.controller
    return c !== null && c.page === "detail"
      && c.detailItem !== null && c.detailItem !== undefined
      && String(c.detailItem.id ?? "") === String(id ?? "")
  }

  function onArtistPageOf(artistId) {
    const c = root.controller
    return c !== null && c.page === "detail"
      && c.detailItem !== null && c.detailItem !== undefined
      && String(c.detailItem.kind ?? "") === "artist"
      && String(c.detailItem.id ?? "") === String(artistId ?? "")
  }

  // The user's playlists for the add-to-playlist cascade, from the
  // loaded library segment; the playlist whose detail page is open
  // is excluded (the track is already travelling with it).
  function playlistCascade() {
    const c = root.controller
    if (c === null || root.item === null) return []
    const bare = function(id) {
      const s = String(id ?? "")
      return s.startsWith("VL") ? s.slice(2) : s
    }
    const here = c.page === "detail" && c.detailItem !== null
        && c.detailItem !== undefined
        && String(c.detailItem.kind ?? "") === "playlist"
      ? bare(c.detailItem.id) : ""
    const out = []
    const pushItem = function(pid, title) {
      if (pid === "" || bare(pid) === here) return
      // Auto playlists are not edit targets: Liked songs are
      // edited with Like (the backend refuses playlistEdit on
      // LM), and New Episodes is a smart collection.
      if (bare(pid) === "LM" || bare(pid) === "RDPN") return
      out.push({ id: "addToPlaylist:" + pid, label: title, icon: "list" })
    }
    // The warm list first (instant at menu open); the loaded
    // library segment is the fallback before it lands.
    const warm = Array.isArray(c.sidebarPlaylists) ? c.sidebarPlaylists : []
    for (let i = 0; i < warm.length; i++) {
      const pid = String(warm[i].id ?? "")
      if (pid !== "" && String(warm[i].kind ?? "playlist") === "playlist")
        pushItem(pid, String(warm[i].title ?? pid))
    }
    if (out.length > 0) return out
    const sections = c.librarySegSections("playlists")
    for (let s = 0; s < sections.length; s++) {
      const items = sections[s].items ?? []
      for (let i = 0; i < items.length; i++) {
        const pid = String(items[i].id ?? "")
        if (pid === "" || String(items[i].kind ?? "") !== "playlist") continue
        pushItem(pid, String(items[i].title ?? pid))
      }
    }
    return out
  }

  function share(forItem) {
    const url = root.shareUrlOf(forItem ?? root.item)
    if (url === "" || root.controller === null) return
    root.lastSharedUrl = url
    VbHost.setClipboardText(url)
    root.controller.notify("Link copied")
  }

  function run(action) {
    if (action === "cancel") {
      root.close()
      return
    }

    const requested = root.confirmation || action
    if ((requested === "addToQueue" || requested === "overwriteQueue")
        && root.inQueueContext(root.item)) {
      root.close()
      return
    }
    if (requested === "removeFromQueue"
        && !root.inQueueContext(root.item)) {
      root.close()
      return
    }
    // The one gate per entry: exactly the predicate its entry was
    // built (and enabled) with below — the action rule for
    // annotated items, widened by the same derived structural
    // fact for unannotated ones (usable). Frontend-only entries
    // (go-to-artist, subscribe, queue removal, the playlist
    // cascade) have no id of their own and gate on their derived
    // fact alone, as their entries do.
    const it = root.item
    const kind = String(it?.kind ?? "")
    const derivedPlay = root.isTrackPlayable(it)
      || root.isCollectionPlayable(it) || root.isPlayableArtist(it)
    let gateOk = false
    if (requested === "play" || requested === "overwriteQueue")
      gateOk = root.hasPlay(it) && root.usable("play", derivedPlay)
        && (requested !== "overwriteQueue" || !root.queueKnownEmpty())
    else if (requested === "playNext")
      gateOk = root.hasPlay(it) && root.usable("playNext", derivedPlay)
    else if (requested === "addToQueue")
      gateOk = root.hasPlay(it) && (kind === "track"
        ? root.usable("addToQueue", derivedPlay)
        : root.usable("play", derivedPlay))
    else if (requested === "startRadio")
      gateOk = root.usable("play", derivedPlay) || root.available("startRadio")
        || root.controller.snapshot.actions?.play?.available === true
    else if (requested === "shuffle")
      gateOk = String(it?.shuffleId ?? "") !== ""
        && (root.usable("play", derivedPlay) || root.available("shuffle")
            || root.controller.snapshot.actions?.play?.available === true)
    else if (requested === "viewCredits")
      gateOk = String(it?.creditsId ?? "") !== ""
        && root.usable("viewCredits", true)
    else if (requested === "openPodcast")
      gateOk = String(it?.podcastId ?? "") !== "" && kind !== "podcast"
    else if (requested === "openEpisode")
      gateOk = String(it?.episodeId ?? "") !== "" && kind !== "episode"
    else if (requested === "saveEpisode")
      gateOk = String(it?.episodeId ?? "") !== ""
        && root.usable("saveEpisode", true)
    else if (requested === "notInterested")
      gateOk = root.structural("notInterested")
        && String(it?.notInterestedToken ?? "") !== ""
        && root.usable("notInterested", true)
    else if (requested === "hideArtist")
      gateOk = root.structural("hideArtist")
        && (String(it?.hideArtistToken ?? "") !== ""
            || String(it?.unhideArtistToken ?? "") !== "")
        && root.usable("hideArtist", true)
    else if (requested === "open")
      gateOk = (root.structural("open")
          || kind === "album" || kind === "playlist"
          || kind === "artist" || kind === "radio")
        && !root.onDetailOf(it?.id)
    else if (requested === "copyLink")
      gateOk = root.shareUrlOf(it) !== ""
    else if (requested === "like") {
      const likeable = root.isTrackPlayable(it)
        && /^[A-Za-z0-9_-]{11}$/.test(String(it?.id ?? ""))
      gateOk = (root.structural("like") || likeable)
        && root.usable("like", likeable)
    }
    else if (requested === "saveToLibrary")
      gateOk = (root.libraryTargetOf(it) !== "" || kind === "album")
        && !root.ownedInLibrary(it)
        && root.usable("saveToLibrary", true)
    else if (requested === "songLibrary")
      gateOk = (String(it?.libraryAddToken ?? "") !== ""
            || String(it?.libraryRemoveToken ?? "") !== "")
          && root.usable("songLibrary", true)
    else if (requested === "download")
      gateOk = (root.structural("download") || derivedPlay)
        && root.usable("download", true)
    else if (requested === "removeDownload" || requested === "deleteFromDevice")
      gateOk = root.isDownloaded(it) && root.usable("removeDownload", true)
    else if (requested === "deleteLocal")
      gateOk = root.structural("deleteLocal")
    else if (requested === "openLocalAlbum" || requested === "openLocalArtist")
      gateOk = root.structural(requested)
    else if (requested === "deletePlaylist")
      gateOk = root.canDeletePlaylist(it)
    else if (requested === "removeFromPlaylist")
      gateOk = root.canRemoveFromPlaylist(it)
    else if (requested === "removeFromHistory")
      gateOk = root.canRemoveFromHistory(it)
    else if (requested === "openArtist" || requested === "subscribe"
        || requested === "removeFromQueue"
        || String(requested).startsWith("addToPlaylist:"))
      gateOk = true
    else
      gateOk = root.controller.hasItemAction(it, requested)
    if (!gateOk) {
      root.close()
      return
    }

    if (root.confirmation === ""
        && (action === "deleteLocal" || action === "removeDownload"
            || action === "deleteFromDevice")) {
      root.confirmation = action
      return
    }

    const item = root.item
    const siblings = root.siblings
    root.close()
    if (String(requested).startsWith("addToPlaylist:")) {
      root.controller.addTrackToPlaylist(
        String(requested).slice("addToPlaylist:".length), item.id)
      return
    }
    switch (requested) {
    case "open": root.controller.activateItem(item, siblings); break
    case "play":
      if (item.kind === "track") root.controller.activateItem(item, siblings)
      else if (root.isMix(item)) root.controller.startRadio(item)
      else root.controller.playCollectionItem(item, false)
      break
    case "playNext": root.controller.playNext(item); break
    case "removeFromQueue":
      root.controller.removeQueueEntry(root.queueEntryIdOf(item))
      break
    case "addToQueue":
      if (item.kind === "track") root.controller.addToQueue(item)
      else if (root.isMix(item)) root.controller.queueRadioTracks(item)
      else root.controller.playCollectionItem(item, true)
      break
    case "overwriteQueue":
      if (item.kind === "track") root.controller.playTracks([item], 0)
      else if (root.isMix(item)) root.controller.startRadio(item)
      else root.controller.playCollectionItem(item, false)
      break
    case "startRadio": root.controller.startRadioForItem(item); break
    case "shuffle": root.controller.startShuffled(item); break
    case "viewCredits": root.controller.viewCredits(item); break
    case "openPodcast":
      root.controller.openItem({ kind: "podcast",
        id: String(item.podcastId ?? ""), title: String(item.podcast ?? "") })
      break
    case "openEpisode":
      root.controller.openItem({ kind: "episode",
        id: String(item.episodeId ?? ""), title: String(item.title ?? "") })
      break
    case "saveEpisode":
      root.controller.saveEpisode(item.id, item.savedForLater !== true)
      break
    case "notInterested": root.controller.notInterested(item); break
    case "hideArtist": root.controller.hideArtist(item); break
    case "openArtist": {
      const target = root.artistTarget(item)
      if (target !== null)
        root.controller.openItem({ kind: "artist", id: target.id,
                                    title: target.title })
      break
    }
    case "copyLink": root.share(item); break
    case "like":
      root.controller.setLiked(String(item.id ?? ""),
        !root.controller.trackLiked(item))
      break
    case "saveToLibrary":
      root.controller.librarySaveForItem(item,
        item.inLibrary !== true, function() { })
      break
    case "songLibrary":
      root.controller.songLibrarySave(item,
        item.inLibrary !== true, function() { })
      break
    case "removeFromPlaylist":
      root.controller.removeTrackFromPlaylist(root.playlistIdOf(item), item)
      break
    case "removeFromHistory":
      root.controller.removeTrackFromHistory(item)
      break
    case "subscribe":
      root.controller.subscribe(root.channelIdOf(item),
        item.subscribed !== true, String(item.id ?? ""),
        function() { })
      break
    case "openLocalAlbum": root.controller.openLocalCollection("album", item); break
    case "openLocalArtist": root.controller.openLocalCollection("artist", item); break
    case "deleteLocal": root.controller.deleteLocalTrack(item.id); break
    case "deletePlaylist":
      root.controller.requestDeletePlaylist(item)
      break
    case "deleteFromDevice": root.controller.removeDownload(item.id, true); break
    case "removeDownload": root.controller.removeDownload(item.id, action === "delete"); break
    case "download":
      if (item.kind === "track") root.controller.downloadTracks([item])
      else root.controller.downloadCollection(item.kind, item.id)
      break
    }
  }

  Connections {
    target: root.controller

    function onItemMenuRequested(item, siblings, anchor, x, y) {
      root.item = item
      root.siblings = siblings
      root.confirmation = ""
      // The add-to-playlist cascade reads the loaded playlists
      // segment; kick its load when a track menu opens unloaded.
      if (root.controller !== null
          && String(item?.kind ?? "") === "track"
          && root.controller.accountAuthenticated
          && root.controller.librarySegPage("playlists") === null)
        root.controller._loadLibrarySegment("playlists", "")
      if (menu.entries.length === 0) {
        menu.close()
        return
      }
      const point = anchor.mapToItem(root, x, y)
      menu.openAt(point.x, point.y)
    }

    function onPageChanged() { root.close() }
  }

  MouseArea {
    anchors.fill: parent
    visible: menu.open
    acceptedButtons: Qt.LeftButton | Qt.RightButton
    onClicked: root.close()
  }

  ContextMenu {
    id: menu

    objectName: "ytMusicItemMenu"
    z: 1
    autoClose: false
    entries: {
      if (root.item === null || root.controller === null) return []
      const it = root.item
      const kind = String(it.kind ?? "")
      if (root.confirmation !== "") {
        // Same predicates run gates the confirmed action on, so
        // the confirmation step can never collapse to Cancel alone
        // for an entry the menu just offered enabled.
        const confirmOk = root.confirmation === "deleteLocal"
          ? root.structural("deleteLocal")
          : root.isDownloaded(it) && root.usable("removeDownload", true)
        if (!confirmOk)
          return [{ id: "cancel", label: "Cancel" }]
        if (root.confirmation === "deleteLocal") {
          return [{ id: "delete", label: "Delete " + String(it.title ?? "file"),
              icon: "trash", iconColor: "red" },
            { separator: true },
            { id: "cancel", label: "Cancel" }]
        }
        if (root.confirmation === "deleteFromDevice") {
          return [{ id: "delete",
            label: "Delete " + String(it.title ?? "file") + " from device",
            icon: "trash", iconColor: "red" },
            { separator: true },
            { id: "cancel", label: "Cancel" }]
        }
        return [{ id: "keep", label: "Remove from list and keep file" },
          { id: "delete", label: "Remove and delete file",
            icon: "trash", iconColor: "red" },
          { separator: true },
          { id: "cancel", label: "Cancel" }]
      }

      const out = []
      const downloaded = root.isDownloaded(it)
      const derivedPlay = root.isTrackPlayable(it)
        || root.isCollectionPlayable(it) || root.isPlayableArtist(it)
      const artistPlay = root.isPlayableArtist(it)
      if (kind === "track") {
        if (root.hasPlay(it)) {
          out.push(root.entry("play", "Play",
            root.usable("play", derivedPlay),
            root.unavailableTip("play"), "play"))
          out.push(root.entry("playNext", "Play next",
            root.usable("playNext", derivedPlay),
            root.unavailableTip("playNext"), "skip-forward"))
          if (!root.inQueueContext(it)) {
            out.push(root.entry("addToQueue", "Add to queue",
              root.usable("addToQueue", derivedPlay),
              root.unavailableTip("addToQueue"), "list-music"))
            out.push(root.entry("overwriteQueue", "Overwrite queue",
              root.usable("play", derivedPlay) && !root.queueKnownEmpty(),
              root.queueKnownEmpty() ? "Queue is empty"
                : root.unavailableTip("play"), "replace"))
          } else {
            out.push(root.entry("removeFromQueue", "Remove from queue",
              root.queueEntryIdOf(it) !== "", "", "clear", "red"))
          }
          if (String(it.shuffleId ?? "") !== "")
            out.push(root.entry("shuffle", "Shuffle",
              root.usable("play", derivedPlay),
              root.unavailableTip("play"), "shuffle"))
          out.push({ separator: true })
          if (root.structural("startRadio") || root.isTrackPlayable(it))
            out.push(root.entry("startRadio", "Start radio",
              root.usable("play", derivedPlay),
              root.unavailableTip("play"), "radio-tower"))
        }
      } else {
        if ((root.structural("open") || kind === "album"
              || kind === "playlist" || kind === "artist" || kind === "radio")
            && !root.onDetailOf(it.id))
          out.push(root.entry("open", "Open", true, "", "arrow-corner"))
        if (root.hasPlay(it)) {
          out.push(root.entry("play", "Play",
            root.usable("play", derivedPlay),
            root.unavailableTip("play"), "play"))
          if (artistPlay) {
            out.push({ separator: true })
            out.push(root.entry("startRadio", "Start radio",
              root.usable("play", derivedPlay),
              root.unavailableTip("play"), "radio-tower"))
          } else {
            if (!root.inQueueContext(it)) {
              out.push(root.entry("addToQueue", "Add to queue",
                root.usable("play", derivedPlay),
                root.unavailableTip("play"), "list-music"))
              out.push(root.entry("overwriteQueue", "Overwrite queue",
                root.usable("play", derivedPlay) && !root.queueKnownEmpty(),
                root.queueKnownEmpty() ? "Queue is empty"
                  : root.unavailableTip("play"), "replace"))
            }
            if (String(it.shuffleId ?? "") !== "")
              out.push(root.entry("shuffle", "Shuffle",
                root.usable("play", derivedPlay),
                root.unavailableTip("play"), "shuffle"))
            out.push({ separator: true })
            if (!root.isMix(it)
                && ((kind === "album" && String(it.id ?? "").startsWith("MPRE"))
                    || (kind === "playlist"
                        && (String(it.id ?? "").startsWith("VL")
                            || String(it.id ?? "").startsWith("PL")))))
              out.push(root.entry("startRadio", "Start radio",
                root.usable("play", derivedPlay),
                root.unavailableTip("play"), "radio-tower"))
          }
        }
      }

      // Playback group ends; related-navigation entries follow.
      // (Start radio already opened this group inside the
      // playback branches above; only separate here when it did
      // not — e.g. a collection with no play entries.)
      if (out.length > 0 && out[out.length - 1].separator !== true
          && out[out.length - 1].id !== "startRadio")
        out.push({ separator: true })

      const artist = root.artistTarget()
      if (artist !== null && !root.onArtistPageOf(artist.id))
        out.push(root.entry("openArtist",
          kind === "playlist" ? "Go to owner" : "Go to artist",
          true, "", "user-artist"))

      if (String(it.creditsId ?? "") !== "")
        out.push(root.entry("viewCredits", "View credits",
          root.usable("viewCredits", true),
          root.unavailableTip("viewCredits"), "info"))
      if (String(it.podcastId ?? "") !== "" && kind !== "podcast")
        out.push(root.entry("openPodcast", "Go to podcast",
          true, "", "mic-on"))
      if (String(it.episodeId ?? "") !== "" && kind !== "episode")
        out.push(root.entry("openEpisode", "Open episode",
          true, "", "clock"))
      if (root.structural("openLocalAlbum"))
        out.push(root.entry("openLocalAlbum", "Open local album",
          true, "", "music-album"))
      if (root.structural("openLocalArtist"))
        out.push(root.entry("openLocalArtist", "Open local artist",
          true, "", "music-artist"))

      // Related-navigation group ends; library actions follow.
      out.push({ separator: true })

      if (kind === "track"
          && (root.structural("like")
              || (root.isTrackPlayable(it)
                  && /^[A-Za-z0-9_-]{11}$/.test(String(it.id ?? ""))))) {
        const liked = root.controller.trackLiked(it)
        out.push(root.entry("like", liked ? "Unlike" : "Like",
          root.usable("like", root.isTrackPlayable(it))
            && !root.controller.librarySaveBusy,
          root.unavailableTip("like"),
          liked ? "heart-filled" : "heart", liked ? "red" : ""))
      }
      if (String(it.episodeId ?? "") !== "") {
        const savedLater = it.savedForLater === true
        out.push(root.entry("saveEpisode",
          savedLater ? "Remove from episodes for later" : "Save for later",
          root.usable("saveEpisode", true),
          root.unavailableTip("saveEpisode"), "clock"))
      }

      if (kind === "album" || kind === "playlist") {
        // Albums resolve their audio-playlist target at action time
        // (cards carry only the MPRE id), playlists derive it from
        // their own id — the entry shows for either shape.
        const target = root.libraryTargetOf(it)
        const derivable = target !== ""
          || (kind === "album" && String(it.id ?? "").startsWith("MPRE"))
        if (!root.isMix(it) && derivable && !root.ownedInLibrary(it)
            && (root.structural("saveToLibrary") || target !== ""
                || kind === "album" || root.inOwnPlaylists(it))) {
          const saved = it.inLibrary === true || root.inOwnPlaylists(it)
          out.push(root.entry("saveToLibrary",
            saved ? "Remove from library" : "Add to library",
            root.usable("saveToLibrary", true),
            root.unavailableTip("saveToLibrary"),
            saved ? "remove" : "plus"))
        }
      }

      if (kind === "track") {
        const hasTokens = String(it.libraryAddToken ?? "") !== ""
          || String(it.libraryRemoveToken ?? "") !== ""
        if (hasTokens) {
          const saved = it.inLibrary === true
          out.push(root.entry("songLibrary",
            saved ? "Remove from library" : "Add to library",
            root.usable("songLibrary", true),
            root.unavailableTip("songLibrary"),
            saved ? "remove" : "plus"))
        }
      }

      if (kind === "artist") {
        const cid = root.channelIdOf()
        if (cid !== "" && !root.onArtistPageOf(it.id)) {
          const subscribed = it.subscribed === true
          const canSubscribe = root.controller.accountWrites
            && !root.controller.offline
          out.push(root.entry("subscribe",
            subscribed ? "Unsubscribe" : "Subscribe", canSubscribe,
            !root.controller.accountWrites
              ? root.controller.signInRequiredReason
              : root.controller.offline ? "Unavailable offline" : "",
            subscribed ? "user-round-check" : "user-round-plus"))
        }
      }

      if (kind === "track") {
        const cascade = root.playlistCascade()
        const addAvailable = root.available("addToPlaylist")
        if (cascade.length > 0 || (root.structural("addToPlaylist") && !addAvailable)) {
          out.push({ id: "addToPlaylist", label: "Add to playlist",
            icon: "plus",
            enabled: addAvailable,
            disabledTip: root.unavailableTip("addToPlaylist"),
            cascade: cascade })
        }
      }

      // Library group ends; share/download follow.
      out.push({ separator: true })

      if (root.shareUrlOf(it) !== "")
        out.push(root.entry("copyLink", "Copy link", true, "", "link"))

      if (kind === "track") {
        if (downloaded) {
          out.push(root.entry("deleteFromDevice", "Delete from device",
            root.usable("removeDownload", true),
            root.unavailableTip("removeDownload"), "trash", "red"))
        } else if (root.structural("download")
            || (root.isTrackPlayable(it) && it.local !== true)) {
          out.push(root.entry("download", "Download",
            root.usable("download", root.isTrackPlayable(it)),
            root.unavailableTip("download"), "download"))
        }
      } else if (!root.isMix(it) && !root.isCollectionDownloaded(it)
          && (root.structural("download") || root.isCollectionPlayable(it))) {
        out.push(root.entry("download", "Download",
          root.usable("download", root.isCollectionPlayable(it)),
          root.unavailableTip("download"), "download"))
      }

      // Share/download group ends; removals and feedback follow.
      out.push({ separator: true })

      // Owned-playlist / history row removal: no derived
      // fallback — the entry shows exactly when the one
      // predicate (canRemove…) that run gates on holds, so
      // an item lacking the action never shows it.
      if (root.canRemoveFromPlaylist(it))
        out.push(root.entry("removeFromPlaylist", "Remove from playlist",
          true, "", "clear", "red"))
      if (root.canRemoveFromHistory(it))
        out.push(root.entry("removeFromHistory", "Remove from history",
          true, "", "trash", "red"))

      if (root.structural("notInterested")
          && String(it.notInterestedToken ?? "") !== "")
        out.push(root.entry("notInterested", "Not interested",
          root.usable("notInterested", true),
          root.unavailableTip("notInterested"), "eye-off"))
      if (root.structural("hideArtist")
          && (String(it.hideArtistToken ?? "") !== ""
              || String(it.unhideArtistToken ?? "") !== "")) {
        const hidden = it.artistHidden === true
        out.push(root.entry("hideArtist",
          String(it.hideArtistLabel ?? "")
            || (hidden ? "Unhide artist" : "Hide artist"),
          root.usable("hideArtist", true),
          root.unavailableTip("hideArtist"), "eye-off"))
      }

      if (root.canDeletePlaylist(it))
        out.push(root.entry("deletePlaylist", "Delete playlist",
          root.canDeletePlaylist(it)
            && !root.controller.librarySaveBusy,
          root.unavailableTip("deletePlaylist"), "trash", "red"))

      if (root.structural("deleteLocal"))
        out.push(root.entry("deleteLocal", "Delete local file…",
          true, "", "trash"))

      // Separators only ever sit between two real entries:
      // drop leading/trailing ones and collapse runs where an
      // empty group left neighbouring boundaries adjacent.
      const cleaned = []
      for (const e of out) {
        if (e.separator === true) {
          if (cleaned.length > 0 && cleaned[cleaned.length - 1].separator !== true)
            cleaned.push(e)
        } else {
          cleaned.push(e)
        }
      }
      if (cleaned.length > 0 && cleaned[cleaned.length - 1].separator === true)
        cleaned.pop()
      return cleaned
    }
    onActivated: entry => root.run(entry.id)
    // The item (and with it the entries) stays until the fade-out
    // lands: clearing on close collapsed the card mid-fade.
    onClosed: { }
  }

  Connections {
    target: menu

    function on_FadeOpacityChanged() {
      if (!menu.open && menu._fadeOpacity <= 0.001) {
        root.item = null
        root.siblings = []
        root.confirmation = ""
      }
    }
  }
}
