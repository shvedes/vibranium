pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.common
import qs.features.apps.ytMusic

ShellRoot {
  YtMusicController {
    id: ctrl

    backend: YtMusicBackend { ready: true }
    snapshot: ({ providerMode: "innertube", authenticated: true,
      account: { state: "signedIn", authenticated: true },
      actions: { open: { available: true }, play: { available: true },
        playNext: { available: true }, addToQueue: { available: true },
        download: { available: true }, removeDownload: { available: true },
        copyLink: { available: true }, openArtist: { available: true },
        saveToLibrary: { available: true }, subscribe: { available: true },
        addToPlaylist: { available: true },
        notInterested: { available: true }, hideArtist: { available: true },
        deletePlaylist: { available: true }, like: { available: true },
        removeFromPlaylist: { available: true },
        createPlaylist: { available: true },
        viewCredits: { available: true }, saveEpisode: { available: true } } })
    property var probeCalls: []
    settings: ({ recentSearches: ["dababy",
      { q: "daft punk", t: "songs" }, { q: "khruangbin", t: "artists" },
      { q: "discovery", t: "albums" }, { q: "mix", t: "playlists" },
      { q: "live set", t: "videos" }, { q: "everything", t: "all" }] })
    property int metadataRequests: 0
    homeLoaded: true
    homeInfo: ({ chips: [
      { title: "Chill", params: "chipchill", selected: false },
      { title: "Focus", params: "chipfocus", selected: true,
        deselectParams: "chipfocusoff" } ] })
    readonly property var fancyItem: ({ kind: "track", id: "dQw4w9WgXcQ",
      title: "Fancy", artist: "Zed Artist",
      artistId: "UC1234567890abcdefghijkl",
      creditsId: "MPTCfixtureCredits01",
      podcastId: "MPSPfixtureShow000001", podcast: "The Show",
      episodeId: "MPEDfixtureEp0000001", savedForLater: false,
      shuffleId: "RDAMPLfixture000001", shuffleParams: "shuffleparams",
      notInterestedToken: "tokNI1", notInterestedUndoToken: "tokNIUndo1",
      hideArtistToken: "tokHide1", unhideArtistToken: "tokUnhide1",
      hideArtistLabel: "Hide artist recommendations", artistHidden: false,
      shareUrl: "https://music.youtube.com/watch?v=dQw4w9WgXcQ",
      actions: ["play", "playNext", "addToQueue", "startRadio",
                "notInterested", "hideArtist", "viewCredits",
                "openPodcast", "openEpisode", "saveEpisode",
                "copyLink", "download"] })
    homeSections: [{ title: "For you", items: [fancyItem] }]

    readonly property var songItems: [
      { kind: "track", id: "fixtureZul1", title: "Zulu", year: 2023, durationSec: 60,
        artist: "Zed Artist", artistId: "UC1234567890abcdefghijkl",
        shareUrl: "https://music.youtube.com/watch?v=fixtureZul1",
        actions: ["play", "playNext", "addToQueue", "startRadio",
                  "openArtist", "like", "download", "copyLink",
                  "addToPlaylist"] },
      { kind: "track", id: "fixtureAlp1", title: "Alpha",
        artist: "Amy Artist", artistId: "UC1234567890abcdefghijkl",
        shareUrl: "https://music.youtube.com/watch?v=fixtureAlp1",
        downloaded: true,
        actions: ["play", "playNext", "addToQueue", "openArtist",
                  "removeDownload", "copyLink", "addToPlaylist"] }
    ]
    readonly property var albumItem: ({ kind: "album", id: "MPREfixtureAlbumId000001", title: "An album",
      artist: "Zed Artist", artistId: "UC1234567890abcdefghijkl",
      libraryTarget: "OLAK1234567890abcdefghij", inLibrary: false,
      shareUrl: "https://music.youtube.com/browse/MPRE1234567890abcdefghij",
      actions: ["open", "play", "download", "openArtist",
                "saveToLibrary", "copyLink"] })

    explorePage: ({
      sections: [
        { items: [
          { kind: "page", id: "FEmusic_charts", title: "Charts" },
          ctrl.albumItem,
          { kind: "page", id: "FEmusic_moods_and_genres_category", title: "Chill" },
          ...ctrl.songItems,
          { kind: "track", itemType: "video", id: "video", title: "A video" },
          { kind: "artist", id: "UC1234567890abcdefghijkl", title: "An artist",
            shareUrl: "https://music.youtube.com/channel/UC1234567890abcdefghijkl",
            actions: ["open", "copyLink"] },
          { kind: "playlist", id: "playlist", title: "A playlist" },
          { kind: "album", id: "long-album",
            title: "A very long album title that overflows the card width definitely" },
          { kind: "playlist", id: "RDfixtureMix000001", title: "Daily Mix",
            artist: "Someone", artistId: "UC1234567890abcdefghijkl",
            shareUrl: "https://music.youtube.com/playlist?list=RDfixtureMix000001",
            actions: ["open", "copyLink"] }
        ] },
        { title: "New albums & singles", items: [ctrl.albumItem],
          more: { kind: "page", id: "FEmusic_new_releases_albums" } }
      ]
    })
    searchType: "all"
    searchDone: true
    searchSections: [{ title: "Results", items: [
      ctrl.songItems[0], Object.assign({}, ctrl.songItems[1], { year: 2022 })
    ] },
      { title: "New albums & singles", items: [ctrl.albumItem] }]

    Component.onCompleted: ctrl._queueTrackListMetadata(ctrl.exploreSections)

    function _call(command, args, onOk, onFail) {
      ctrl.probeCalls.push({ cmd: command,
        args: JSON.parse(JSON.stringify(args ?? {})) })
      if (command === "libraryPlaylists") {
        onOk({ state: "ready", source: "cache", items: [
          { kind: "playlist", id: "VLPLlistOne00000001", title: "Chill" },
          { kind: "playlist", id: "VLPLlistTwo00000001", title: "Workout" } ] })
        return 1
      }
      if (command === "settingsSet") {
        const merged = Object.assign({}, ctrl.settings)
        merged[String(args.key ?? "")] = args.value
        ctrl.settings = merged
        onOk({ settings: merged })
        return 1
      }
      if (command === "playlistCreate") {
        onOk({ playlistId: "PLnew123", browseId: "VLPLnew123" })
        return 1
      }
      if (command === "playlistEdit" && Array.isArray(args.add)
          && args.add.length > 0) {
        onOk({ added: [{ videoId: String(args.add[0]),
          setVideoId: "SETAPPENDED1" }] })
        return 1
      }
      if (["queueAppend", "queuePlayNext", "playTracks", "playCollection",
           "librarySave", "subscribe", "download", "downloadRemove",
           "playlistEdit", "playlistDelete", "setLiked",
           "recommendationFeedback",
           "episodeSave", "suggestionRemove"]
          .indexOf(command) >= 0) {
        onOk({})
        return 1
      }
      if (command === "suggest") {
        onOk({ queries: ["ninajirachi live", "ninajirachi songs"],
          history: [{ query: "ninajirachi", feedbackToken: "tokHist1" }],
          items: [] })
        return 1
      }
      if (command === "browse" && args.kind === "search"
          && args.searchType === "artists") {
        onOk({ sections: [{ title: "Artists", items: [
          { kind: "artist", id: "UC2222222222222222222222",
            title: "B Two" }] }] })
        return 1
      }
      if (command === "browse" && args.kind === "home") {
        // Async like the real backend: the synchronous window
        // after a tap shows the local selection flip, not this
        // reply overwriting it.
        Qt.callLater(function() {
          onOk({ title: "", info: { chips: [
            { title: "Chill", params: "chipchill", selected: false },
            { title: "Focus", params: "chipfocus", selected: true,
              deselectParams: "chipfocusoff" } ] },
            sections: [{ title: "For you", items: [
              { kind: "track", id: "dQw4w9WgXcQ", title: "Fancy" } ] }] })
        })
        return 1
      }
      if (command === "browse" && args.kind === "album") {
        onOk({ info: { radioId: "RDAMPLOLAKfixture000001" }, sections: [] })
        return 1
      }
      if (command === "browse" && args.kind === "credits") {
        onOk({ title: "Fancy credits", info: { credits: [
          { title: "Vocals", names: ["Zed Artist"] } ] } })
        return 1
      }
      if (command === "browse" && args.kind === "podcast") {
        const cont = String(args.continuation ?? "")
        const ep = function(i) {
          return { kind: "track", id: "ep" + String(i).padStart(9, "0"),
            title: "Episode " + i, artist: "Fake Author",
            podcastId: "MPSPfakeShow00000001", podcast: "Fake Show",
            episodeId: "MPEDfakeEp" + String(i).padStart(8, "0"),
            date: "Dec 1, 2026", progress: i === 1 ? 45 : i === 2 ? 100 : 0,
            durationSec: 1800, itemType: "episode" }
        }
        onOk({ kind: "podcast", title: "Fake Show",
          info: { author: "Fake Author", description: "A fake show",
            artworkUrl: "", libraryTarget: "MPSPfakeShow00000001",
            inLibrary: false },
          sections: [{ title: "Episodes",
            items: cont === "" ? [ep(1), ep(2)] : [ep(3)] }],
          continuation: cont === "" ? "podcast-cont-2" : "" })
        return 1
      }
      if (command === "browse" && args.kind === "episode") {
        onOk({ kind: "episode", title: "Episode 1",
          info: { track: { kind: "track", id: "ep000000001",
              title: "Episode 1", artist: "Fake Author",
              podcastId: "MPSPfakeShow00000001", podcast: "Fake Show",
              episodeId: "MPEDfakeEp00000001", durationSec: 1800 },
            podcast: "Fake Show", podcastId: "MPSPfakeShow00000001",
            description: "Full notes here", date: "Dec 1, 2026",
            views: "1,234 views", progress: 45, savedForLater: false },
          sections: [] })
        return 1
      }
      if (command === "browse" && args.kind === "radio") {
        onOk({ sections: [{ items: [ctrl.songItems[1], ctrl.songItems[0],
          { kind: "track", id: "fixtureRad2", title: "Radio Two",
            artist: "Amy Artist" }] }] })
        return 1
      }
      if (command === "browse" && args.kind === "library") {
        onOk({ sections: [{ title: "Playlists", items: [
          { kind: "playlist", id: "PLlistOne00000001", title: "Chill" },
          { kind: "playlist", id: "PLlistTwo00000001", title: "Workout" }
        ] }] })
        return 1
      }
      if (command !== "browse" || args.kind !== "trackMetadata")
        return 0
      ctrl.metadataRequests++
      const zulu = args.browseId === "fixtureZul1"
      const track = { id: args.browseId, album: zulu ? "Zulu Album" : "Alpha Album",
        year: zulu ? 2000 : 2022, durationSec: zulu ? 999 : 185 }
      Qt.callLater(() => onOk({ track }))
      return ctrl.metadataRequests
    }
  }

  Window {
    id: win

    width: 1200
    height: 900
    visible: true
    property bool _podcastDeferred: false

    ExplorePage { id: explore; anchors.fill: parent; controller: ctrl }
    SearchPage { id: search; anchors.fill: parent; controller: ctrl }
    HomePage { id: home; anchors.fill: parent; controller: ctrl }
    PodcastPage { id: podcastPage; anchors.fill: parent; controller: ctrl }
    EpisodePage { id: episodePage; anchors.fill: parent; controller: ctrl }
    CreditsDialog {
      anchors.fill: parent
      z: 40
      controller: ctrl
    }
    DeletePlaylistDialog {
      anchors.fill: parent
      z: 41
      controller: ctrl
    }

    // Internal module type: instantiate by file component.
    property var itemMenu: null
    Component.onCompleted: {
      const comp = Qt.createComponent(
        Qt.resolvedUrl("features/apps/ytMusic/BrowseItemMenu.qml"))
      itemMenu = comp.createObject(win.contentItem, { controller: ctrl, z: 50 })
      itemMenu.anchors.fill = win.contentItem
    }

    function matching(item, predicate) {
      const results = predicate(item) ? [item] : []
      for (const child of item.children)
        results.push(...win.matching(child, predicate))
      return results
    }

    function effVisible(item) {
      let cur = item
      while (cur !== null && cur !== undefined) {
        if (cur.visible === false) return false
        cur = cur.parent
      }
      return true
    }

    function menuEntriesFor(item, siblings) {
      ctrl.itemMenuRequested(item, siblings, search, 10, 10)
      const menu = win.matching(itemMenu,
        it => it.objectName === "ytMusicItemMenu")[0]
      win.require(menu !== undefined, "context menu exists")
      return menu.entries ?? []
    }

    function lastCall(cmd) {
      const hits = ctrl.probeCalls.filter(c => c.cmd === cmd)
      return hits.length > 0 ? hits[hits.length - 1] : null
    }

    function checkMenu() {
      // Track row: universal entries in order.
      let entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      console.log("##KV## menu.contextPublished="
        + (ContextMenuState.anyOpen === true))
      console.log("##KV## menu.track="
        + entries.map(e => e.label).join("|"))
      console.log("##KV## menu.trackIcons="
        + entries.map(e => e.icon ?? "").join("|"))
      win.require(entries.map(e => e.label).join("|")
        === "Play|Play next|Add to queue|Overwrite queue||Start radio|Go to artist||Like|Add to playlist||Copy link|Download",
        "track menu entries (got " + entries.map(e => e.label).join("|") + ")")
      itemMenu.run("playNext")
      win.require(win.lastCall("queuePlayNext") !== null, "playNext recorded")
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      itemMenu.run("addToQueue")
      win.require(win.lastCall("queueAppend") !== null, "addToQueue recorded")
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      itemMenu.run("overwriteQueue")
      const played = win.lastCall("playTracks")
      win.require(played !== null && played.args.tracks.length === 1,
        "overwrite queue plays the single track")
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      itemMenu.run("startRadio")
      const radioBrowse = ctrl.probeCalls.filter(c => c.cmd === "browse" && c.args.kind === "radio")
      console.log("##KV## menu.radioStarted=" + (radioBrowse.length > 0))
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      itemMenu.run("copyLink")
      console.log("##KV## menu.sharedUrl=" + itemMenu.lastSharedUrl)
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      itemMenu.run("download")
      win.require(win.lastCall("download") !== null, "download recorded")

      // Album card: collections' entries, library toggle state.
      entries = win.menuEntriesFor(ctrl.albumItem, [ctrl.albumItem])
      console.log("##KV## menu.album="
        + entries.map(e => e.label).join("|"))
      win.require(entries.map(e => e.label).join("|")
        === "Open|Play|Add to queue|Overwrite queue||Start radio|Go to artist||Add to library||Copy link|Download",
        "album menu entries (got " + entries.map(e => e.label).join("|") + ")")
      itemMenu.run("saveToLibrary")
      const saved = win.lastCall("librarySave")
      win.require(saved !== null
        && saved.args.playlistId === "OLAK1234567890abcdefghij"
        && saved.args.saved === true, "add-to-library recorded")
      entries = win.menuEntriesFor(ctrl.albumItem, [ctrl.albumItem])
      itemMenu.run("addToQueue")
      const appended = win.lastCall("playCollection")
      win.require(appended !== null && appended.args.mode === "append",
        "collection add-to-queue uses append mode")
      entries = win.menuEntriesFor(ctrl.albumItem, [ctrl.albumItem])
      itemMenu.run("startRadio")
      const albumRadio = ctrl.probeCalls.filter(c => c.cmd === "browse" && c.args.kind === "radio")
      console.log("##KV## menu.albumRadio=" + (albumRadio.length > 0
        && albumRadio[albumRadio.length - 1].args.browseId === "RDAMPLOLAKfixture000001"))

      // Artist card: open / subscribe / share.
      const artistItem = ctrl.exploreSections[0].items
        .find(i => i.kind === "artist")
      entries = win.menuEntriesFor(artistItem, [artistItem])
      console.log("##KV## menu.artist="
        + entries.map(e => e.label).join("|"))
      win.require(entries.map(e => e.label).join("|") === "Open||Subscribe||Copy link",
        "artist menu entries (got " + entries.map(e => e.label).join("|") + ")")
      itemMenu.run("subscribe")
      const sub = win.lastCall("subscribe")
      win.require(sub !== null
        && sub.args.channelId === "UC1234567890abcdefghijkl"
        && sub.args.subscribed === true, "subscribe recorded")

      // Signed-out availability: the library entry stays, disabled,
      // with the sign-in reason as its tip.
      const savedSnap = ctrl.snapshot
      const actions = Object.assign({}, ctrl.snapshot.actions,
        { saveToLibrary: { available: false, reason: "sign-in-required" } })
      ctrl.snapshot = Object.assign({}, ctrl.snapshot, { actions: actions,
        authenticated: false, account: { state: "signedOut" } })
      entries = win.menuEntriesFor(ctrl.albumItem, [ctrl.albumItem])
      const saveEntry = entries.find(e => e.id === "saveToLibrary")
      win.require(saveEntry !== undefined, "save entry survives signed-out")
      console.log("##KV## menu.saveDisabled="
        + (saveEntry.enabled === false))
      console.log("##KV## menu.saveTip=" + String(saveEntry.disabledTip ?? ""))
      // Derived applicability: no structural actions, no shareUrl —
      // item facts alone still yield the universal entries.
      const bare = { kind: "track", id: "dQw4w9WgXcQ", title: "Bare",
        artist: "Zed Artist", artistId: "UC1234567890abcdefghijkl" }
      entries = win.menuEntriesFor(bare, [bare])
      console.log("##KV## menu.bareTrack="
        + entries.map(e => e.label).join("|"))
      win.require(entries.map(e => e.label).join("|")
        === "Play|Play next|Add to queue|Overwrite queue||Start radio|Go to artist||Like|Add to playlist||Copy link|Download",
        "derived track entries (got " + entries.map(e => e.label).join("|") + ")")
      // Queue entry: the track is already queued, so the menu drops
      // the queue-mutating duplicates (Add / Overwrite).
      const queuedItem = Object.assign({}, ctrl.songItems[0],
        { _queueEntryId: "entry-1" })
      entries = win.menuEntriesFor(queuedItem, [queuedItem])
      console.log("##KV## menu.queuedTrack="
        + entries.map(e => e.label).join("|"))
      win.require(!entries.some(e => e.id === "addToQueue")
        && !entries.some(e => e.id === "overwriteQueue"),
        "queue entries are suppressed on a queue row")
      const removeEntry = entries.find(e => e.id === "removeFromQueue")
      win.require(removeEntry !== undefined
        && removeEntry.icon === "clear" && removeEntry.iconColor === "red",
        "remove-from-queue carries the red mop")
      itemMenu.run("removeFromQueue")
      const removedEntry = win.lastCall("queueRemove")
      win.require(removedEntry !== null
        && removedEntry.args.entryId === "entry-1",
        "remove-from-queue sends the entry id")
      // Context suppression: already on that artist's page.
      ctrl.page = "detail"
      ctrl.detailItem = { kind: "artist",
        id: "UC1234567890abcdefghijkl", title: "Zed Artist" }
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      console.log("##KV## menu.onArtistPage="
        + entries.map(e => e.label).join("|"))
      win.require(!entries.some(e => e.id === "openArtist"),
        "Go to artist is suppressed on the artist page")
      ctrl.page = "home"
      ctrl.detailItem = null
      ctrl.snapshot = savedSnap

      // Mix card: radio play/queue, no artist jump, no download.
      const mixItem = ctrl.exploreSections[0].items
        .find(i => String(i.id ?? "").startsWith("RD"))
      entries = win.menuEntriesFor(mixItem, [mixItem])
      console.log("##KV## menu.mix=" + entries.map(e => e.label).join("|"))
      win.require(entries.map(e => e.label).join("|")
        === "Open|Play|Add to queue|Overwrite queue||Copy link",
        "mix menu entries (got " + entries.map(e => e.label).join("|") + ")")
      itemMenu.run("play")
      win.require(win.lastCall("playTracks") !== null,
        "mix play goes through the radio browse")
      entries = win.menuEntriesFor(mixItem, [mixItem])
      itemMenu.run("addToQueue")
      console.log("##KV## menu.mixQueued=" + (win.lastCall("queueAppend") !== null))

      // Downloaded track: delete-from-device instead of Download.
      entries = win.menuEntriesFor(ctrl.songItems[1], ctrl.songItems)
      console.log("##KV## menu.downloadedTrack="
        + entries.map(e => e.label).join("|"))
      win.require(entries.map(e => e.label).join("|")
        === "Play|Play next|Add to queue|Overwrite queue||Start radio|Go to artist||Like|Add to playlist||Copy link|Delete from device",
        "downloaded track entries (got " + entries.map(e => e.label).join("|") + ")")
      itemMenu.run("deleteFromDevice")
      itemMenu.run("delete")
      const removed = win.lastCall("downloadRemove")
      console.log("##KV## menu.deletedFromDevice="
        + (removed !== null && removed.args.deleteFile === true))

      // Add-to-playlist cascade from the warm sidebar list.
      ctrl.requestLibraryPlaylists()
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      const addEntry = entries.find(e => e.id === "addToPlaylist")
      win.require(addEntry !== undefined, "add-to-playlist entry exists")
      console.log("##KV## menu.cascade="
        + (addEntry.cascade ?? []).map(e => e.label).join("|"))
      itemMenu.run("addToPlaylist:VLPLlistOne00000001")
      const addedTo = win.lastCall("playlistEdit")
      console.log("##KV## menu.addedToPlaylist="
        + (addedTo !== null && addedTo.args.playlistId === "VLPLlistOne00000001"
           && addedTo.args.add?.[0] === "fixtureZul1"))
      // Like from the menu (search rows carry no heart lane).
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      itemMenu.run("like")
      console.log("##KV## menu.likedFromMenu="
        + (ctrl.trackLiked(ctrl.songItems[0]) === true))
      // The cascade never offers the auto playlists as targets.
      ctrl.sidebarPlaylists = [{ kind: "playlist", id: "VLLM",
          title: "Liked Music" },
        { kind: "playlist", id: "VLPLreal123", title: "Real" }]
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      const casc = entries.find(e => e.id === "addToPlaylist")
      console.log("##KV## menu.cascadeSkipsAuto="
        + ((casc?.cascade ?? []).map(e => e.label).join("|") === "Real"))
      ctrl.sidebarPlaylists = []
      // A just-created first playlist appears in the cascade
      // live (optimistic warm-list insert from the create reply).
      ctrl.createPlaylist("Fresh", function() { })
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      const casc2 = entries.find(e => e.id === "addToPlaylist")
      console.log("##KV## menu.createdAppearsLive="
        + ((casc2?.cascade ?? []).some(e => e.label === "Fresh")))
      // A segment reload landing without the new playlist (server
      // propagation race) keeps the optimistic entry merged in.
      ctrl._setLibSeg("playlists", { page: { sections: [{ title: "",
        items: [{ kind: "playlist", id: "VLPLold", title: "Old" }] }] },
        loading: false, appending: false })
      ctrl._markLibSegStale("playlists")
      ctrl._loadLibrarySegment("playlists", "")
      console.log("##KV## seg.liveAfterReload="
        + ctrl.librarySegSections("playlists").some(sec =>
            (sec.items ?? []).some(it => String(it?.title ?? "") === "Fresh")))
      ctrl.sidebarPlaylists = []
      // WP-37 entries on a fully-loaded track.
      entries = win.menuEntriesFor(ctrl.fancyItem, [ctrl.fancyItem])
      console.log("##KV## menu.fancy=" + entries.map(e => e.label).join("|"))
      win.require(entries.map(e => e.label).join("|")
        === "Play|Play next|Add to queue|Overwrite queue|Shuffle||Start radio|Go to artist|View credits|Go to podcast|Open episode||Like|Save for later|Add to playlist||Copy link|Download||Not interested|Hide artist recommendations",
        "fancy track entries (got " + entries.map(e => e.label).join("|") + ")")
      itemMenu.run("viewCredits")
      console.log("##KV## menu.creditsOpened=" + (ctrl.creditsOpen === true))
      console.log("##KV## menu.creditsGroup="
        + String(ctrl.creditsReply.info?.credits?.[0]?.title ?? ""))
      const creditsDlg = win.matching(win.contentItem,
        it => it.objectName === "creditsDialog")[0]
      console.log("##KV## menu.creditsDialogVisible="
        + (creditsDlg !== undefined && creditsDlg.visible === true))
      const creditsHeading = win.matching(win.contentItem,
        it => it.text === "Fancy credits")[0]
      console.log("##KV## menu.creditsHeadingShown="
        + (creditsHeading !== undefined && creditsHeading.visible === true))
      console.log("##KV## credits.focused="
        + (creditsDlg !== undefined && creditsDlg.activeFocus === true))
      console.log("##KV## credits.hoverBlocked="
        + (ContextMenuState.hoverBlocked === true))
      if (creditsDlg !== undefined) creditsDlg.close()
      else ctrl.closeCredits()
      console.log("##KV## credits.focusReturned="
        + (creditsDlg !== undefined && creditsDlg.activeFocus !== true))
      console.log("##KV## credits.hoverReleased="
        + (ContextMenuState.hoverBlocked === false))
      entries = win.menuEntriesFor(ctrl.fancyItem, [ctrl.fancyItem])
      itemMenu.run("saveEpisode")
      const epSave = win.lastCall("episodeSave")
      console.log("##KV## menu.savedEpisode="
        + (epSave !== null && epSave.args.videoId === "dQw4w9WgXcQ"
           && epSave.args.saved === true))
      entries = win.menuEntriesFor(ctrl.fancyItem, [ctrl.fancyItem])
      itemMenu.run("notInterested")
      const fb1 = win.lastCall("recommendationFeedback")
      console.log("##KV## menu.notInterestedSent="
        + (fb1 !== null && fb1.args.feedbackToken === "tokNI1"))
      console.log("##KV## menu.itemRemoved="
        + (ctrl.isItemHidden(ctrl.fancyItem) === true))
      const undoEntry = ctrl.notifications.find(n => n.actionLabel === "Undo")
      console.log("##KV## menu.undoOffered="
        + (undoEntry !== undefined && undoEntry.actionLabel === "Undo"))
      if (undoEntry !== undefined && typeof undoEntry.action === "function")
        undoEntry.action()
      const fb2 = win.lastCall("recommendationFeedback")
      console.log("##KV## menu.undoCalled="
        + (fb2 !== null && fb2.args.feedbackToken === "tokNIUndo1"))
      entries = win.menuEntriesFor(ctrl.fancyItem, [ctrl.fancyItem])
      itemMenu.run("hideArtist")
      const fb3 = win.lastCall("recommendationFeedback")
      console.log("##KV## menu.hideArtistSent="
        + (fb3 !== null && fb3.args.feedbackToken === "tokHide1"))
      // Playlist deletion: the broadcast is consumed, the entry
      // hides in place, and an open Library reloads its segment
      // instead of keeping the stale page on screen.
      ctrl._setLibSeg("playlists", { page: { sections: [{ items: [
        { kind: "playlist", id: "VLPLgone1234567890", title: "Gone" }] }] },
        loading: false, appending: false })
      ctrl._markApplied("playlistDelete",
        ctrl._playlistScopes("VLPLgone1234567890"))
      ctrl.page = "library"
      ctrl._onLibraryChanged({ command: "playlistDelete",
        scopes: ["playlist:VLPLgone1234567890", "library:playlists"] })
      ctrl._leaveDeletedPlaylist("VLPLgone1234567890")
      console.log("##KV## delete.hiddenInLibrary="
        + ctrl.isItemHidden({ kind: "playlist",
            id: "VLPLgone1234567890" }))
      console.log("##KV## delete.segmentReloaded="
        + (ctrl._libSegStale.playlists !== true))
      // Suggestion add onto an EMPTY open playlist: the track
      // must appear in the page's track list live (the first
      // section is synthesized) and leave the suggestions batch.
      ctrl.page = "detail"
      ctrl.detailItem = { kind: "playlist", id: "VLPLemptyTest01" }
      ctrl.detail = { title: "Empty", info: { trackCount: 0 }, sections: [] }
      ctrl.suggestionsPlaylistId = "PLemptyTest01"
      ctrl.suggestionsItems = [{ kind: "track", id: "sugTrack1",
        title: "Sug" }]
      ctrl.addSuggestion(ctrl.suggestionsItems[0])
      console.log("##KV## suggestAppendedToEmpty="
        + (ctrl.detailTracks.length === 1
          && String(ctrl.detailTracks[0]?.id ?? "") === "sugTrack1"))
      console.log("##KV## suggestRowDropped="
        + ctrl.isItemHidden({ kind: "track", id: "sugTrack1" }))
      entries = win.menuEntriesFor(ctrl.detailTracks[0], ctrl.detailTracks)
      console.log("##KV## suggestAppendedRemovable="
        + entries.some(e => e.id === "removeFromPlaylist"))
      // Empty queue: Overwrite queue disables with its reason.
      const savedSnap3 = ctrl.snapshot
      ctrl.snapshot = Object.assign({}, ctrl.snapshot, { queueLength: 0 })
      entries = win.menuEntriesFor(ctrl.songItems[0], ctrl.songItems)
      const owEntry = entries.find(e => e.id === "overwriteQueue")
      console.log("##KV## menu.overwriteDisabledEmpty="
        + (owEntry !== undefined && owEntry.enabled === false))
      console.log("##KV## menu.overwriteEmptyTip="
        + String(owEntry?.disabledTip ?? ""))
      ctrl.snapshot = savedSnap3
      // Context-menu playlist deletion: entry → in-menu
      // confirmation → controller delete, entry hides in place.
      const delItem = { kind: "playlist", id: "VLPLdelete123456",
        title: "Doomed", actions: ["open", "play", "deletePlaylist",
          "copyLink"] }
      entries = win.menuEntriesFor(delItem, [delItem])
      console.log("##KV## deleteMenu.hasEntry="
        + entries.some(e => e.id === "deletePlaylist"))
      itemMenu.run("deletePlaylist")
      const delDlg = win.matching(win.contentItem,
        it => it.objectName === "deletePlaylistDialog")[0]
      console.log("##KV## deleteMenu.confirming="
        + (ctrl.pendingPlaylistDelete !== null
          && String(ctrl.pendingPlaylistDelete?.title ?? "") === "Doomed"))
      console.log("##KV## deleteMenu.dialogVisible="
        + (delDlg !== undefined && delDlg.visible === true))
      const confirmBtn = delDlg !== undefined ? win.matching(delDlg,
        it => it.objectName === "deletePlaylistConfirmButton")[0] : undefined
      if (confirmBtn !== undefined) confirmBtn.clicked()
      const delCall = win.lastCall("playlistDelete")
      console.log("##KV## deleteMenu.sent=" + (delCall !== null
        && delCall.args.playlistId === "VLPLdelete123456"))
      console.log("##KV## deleteMenu.hiddenAfter="
        + ctrl.isItemHidden(delItem))
      // An own playlist on a Home shelf gets no "Add to library":
      // its id is already in the warm own-playlists list.
      ctrl.sidebarPlaylists = [{ kind: "playlist",
        id: "VLPLown123456789", title: "Own" }]
      const ownEntries = win.menuEntriesFor(
        { kind: "playlist", id: "VLPLown123456789", title: "Own",
          actions: ["open", "play", "saveToLibrary", "copyLink"] },
        [])
      console.log("##KV## menu.ownNoSaveEntry="
        + !ownEntries.some(e => e.id === "saveToLibrary"))
      // A saved catalog playlist (VLOLAK) in the library: no
      // delete entry, and the save entry reads Remove.
      ctrl.sidebarPlaylists = [{ kind: "playlist",
        id: "VLOLAKsaved123", title: "Saved" }]
      const savedEntries = win.menuEntriesFor(
        { kind: "playlist", id: "VLOLAKsaved123", title: "Saved",
          actions: ["open", "play", "saveToLibrary", "deletePlaylist",
            "copyLink"] }, [])
      console.log("##KV## menu.savedRemoveEntry="
        + (String(savedEntries.find(e => e.id === "saveToLibrary")?.label
            ?? "") === "Remove from library"))
      console.log("##KV## menu.savedNoDelete="
        + !savedEntries.some(e => e.id === "deletePlaylist"))
      // A just-created playlist (optimistic item, no actions
      // annotated yet) still offers Delete via the derived fact.
      ctrl.sidebarPlaylists = [{ kind: "playlist",
        id: "VLPLfresh123", title: "Fresh" }]
      const freshEntries = win.menuEntriesFor(
        { kind: "playlist", id: "VLPLfresh123", title: "Fresh" }, [])
      console.log("##KV## menu.freshHasDelete="
        + freshEntries.some(e => e.id === "deletePlaylist"
            && e.enabled === true))
      ctrl.sidebarPlaylists = []
      ctrl.page = "home"
      ctrl.detailItem = null
      console.log("##KV## menu.ok=true")
    }

    function checkSearchActivation() {
      // Search is not a listening context: activating a result plays
      // only that track, then appends its (deduped) radio
      // continuation. Everywhere else the shown list still queues
      // from the clicked item.
      const before = ctrl.probeCalls.length
      ctrl.page = "search"
      ctrl.activateItem(ctrl.songItems[1], ctrl.songItems)
      const played = win.lastCall("playTracks")
      console.log("##KV## search.playedSingle="
        + (played !== null && played.args.tracks.length === 1
           && played.args.tracks[0].id === "fixtureAlp1"))
      win.require(played !== null && played.args.tracks.length === 1
        && played.args.tracks[0].id === "fixtureAlp1",
        "search activation queues only the selected track")
      const radios = ctrl.probeCalls.slice(before)
        .filter(c => c.cmd === "browse" && c.args.kind === "radio")
      console.log("##KV## search.radioSeed="
        + (radios.length > 0 ? String(radios[0].args.browseId ?? "") : ""))
      const appends = ctrl.probeCalls.slice(before)
        .filter(c => c.cmd === "queueAppend")
        .map(c => String(c.args.track?.id ?? ""))
      console.log("##KV## search.radioAppended=" + appends.join("|"))
      win.require(appends.join("|") === "fixtureZul1|fixtureRad2",
        "search activation appends the deduped radio continuation (got "
          + appends.join("|") + ")")
      ctrl.page = "home"
      ctrl.activateItem(ctrl.songItems[1], ctrl.songItems)
      const ctx = win.lastCall("playTracks")
      console.log("##KV## context.playedList="
        + (ctx !== null ? ctx.args.tracks.map(t => t.id).join("|") : ""))
      win.require(ctx !== null && ctx.args.tracks.length === 2
        && ctx.args.startIndex === 1,
        "non-search activation still queues the shown list from the item")
      ctrl.page = "home"
    }

    function checkPodcastEpisode() {
      // The episode line-3 subtree is Loader-created; give the
      // delegates a frame to materialize before asserting on it.
      if (win._podcastDeferred !== true) {
        win._podcastDeferred = true
        Qt.callLater(function() { win.checkPodcastEpisode() })
        return
      }
      ctrl.openItem({ kind: "artist", id: "MPSPfakeShow00000001",
                      title: "Fake Show" })
      console.log("##KV## podcast.routedFromArtist="
        + (ctrl.page === "podcast"))
      console.log("##KV## podcast.episodes=" + ctrl.podcastEpisodes.length)
      const artFallback = win.matching(podcastPage,
        it => it.objectName === "podcastArtFallback")[0]
      const artImage = artFallback !== undefined
        ? artFallback.parent.children.find(it => it.artUrl !== undefined)
        : undefined
      console.log("##KV## podcast.artFallbackMatches="
        + (artFallback !== undefined && artImage !== undefined
          && artFallback.visible === (artImage.status !== Image.Ready)))
      const rows = win.matching(podcastPage,
        item => item.detailsMode === true)
      console.log("##KV## podcast.rows=" + rows.length)
      const bars = rows.length > 0
        ? win.matching(rows[0], it => it.objectName === "trackProgressBar")
        : []
      console.log("##KV## podcast.progressBar=" + (bars.length > 0
        && bars[0].visible === true))
      const remaining = rows.length > 0
        ? win.matching(rows[0], it => it.objectName === "episodeRemainingText")
        : []
      console.log("##KV## podcast.remaining="
        + (remaining.length > 0 ? remaining[0].text : ""))
      const playedBars = rows.length > 1
        ? win.matching(rows[1], it => it.objectName === "trackProgressBar")
        : []
      const playedText = rows.length > 1
        ? win.matching(rows[1], it => it.text === "Played"
            && it.visible === true)
        : []
      console.log("##KV## podcast.playedShown=" + (playedText.length > 0))
      console.log("##KV## podcast.playedBarHidden="
        + (playedBars.length === 0 || playedBars[0].visible !== true))
      ctrl.openItem({ kind: "episode", id: "MPEDfakeEp00000001",
                      title: "Episode 1" })
      const saveBtn = win.matching(episodePage,
        it => it.objectName === "episodeSaveButton")[0]
      win.require(saveBtn !== undefined, "episode save button renders")
      console.log("##KV## episode.saveLabelBefore=" + saveBtn.label)
      saveBtn.clicked()
      console.log("##KV## episode.savedAfterClick=" + saveBtn.label)
      const epSave = win.lastCall("episodeSave")
      console.log("##KV## episode.saveSent="
        + (epSave !== null && epSave.args.saved === true))
    }

    function checkSuggest() {
      const field = win.matching(search, it =>
        it.input !== undefined
        && it.placeholder === "Search or paste a YouTube Music link")[0]
      win.require(field !== undefined, "search field found")
      search.focusSearch()
      console.log("##KV## search.focusedAtOpen=" + (field.focused === true))
      console.log("##KV## search.widthMatchesChips="
        + (field.width === search.chipRowItem.implicitWidth))
      search.releaseSearchFocusOutside({ x: field.x + field.width + 60,
        y: field.y + 4 })
      console.log("##KV## search.releasedOutside=" + (field.focused !== true))
      field.grabFocus()
      search.releaseSearchFocusOutside({ x: field.x + 4, y: field.y + 4 })
      console.log("##KV## search.keptInside=" + (field.focused === true))
      ctrl.editSearchQuery("nin")
      ctrl.requestSuggest("nin")
      const dd = win.matching(search, it =>
        it.title === "Suggestions" && it.entries !== undefined)[0]
      win.require(dd !== undefined, "suggest dropdown exists")
      console.log("##KV## suggest.labels="
        + (dd.entries ?? []).map(e => e.label).join("|"))
      const rm = win.matching(search,
        it => it.objectName === "suggestionRemoveButton")[0]
      win.require(rm !== undefined, "history remove button renders")
      rm.clicked()
      const removed = win.lastCall("suggestionRemove")
      console.log("##KV## suggest.removed="
        + (removed !== null && removed.args.feedbackToken === "tokHist1"))
      ctrl.editSearchQuery("")
      ctrl.requestSuggest("")
      field.input.focus = false
    }

    function checkRecents() {
      try {
        const headings = win.matching(search, item =>
          win.effVisible(item) && item.font?.pixelSize === 24)
        console.log("##KV## recents.sections="
          + headings.map(h => h.text).join("|"))
        const rows = win.matching(search, item =>
          win.effVisible(item) && item.objectName === "recentSearchRow")
        const tiles = win.matching(search, item =>
          win.effVisible(item) && item.objectName === "recentSearchTile")
        console.log("##KV## recents.rows=" + rows.length)
        console.log("##KV## recents.tiles=" + tiles.length)
        win.require(headings.map(h => h.text).join("|")
          === "Songs|Videos|Artists|Albums|Playlists|All",
          "recent sections group by type in chip order (got "
            + headings.map(h => h.text).join("|") + ")")
        win.require(rows.length === 4 && tiles.length === 3,
          "list sections render rows, collection sections render tiles (got rows "
            + rows.length + " tiles " + tiles.length + ")")
        // Recents follow the chip: artists only, then the per-chip
        // empty state for a type with no recents.
        ctrl.setSearchType("artists")
        const artistHeads = win.matching(search, item =>
          win.effVisible(item) && item.font?.pixelSize === 24)
        console.log("##KV## recents.artistsOnly="
          + artistHeads.map(h => h.text).join("|"))
        ctrl.setSearchType("podcasts")
        const emptyText = win.matching(search, item =>
          win.effVisible(item)
          && item.text === "No recent Podcasts searches")[0]
        console.log("##KV## recents.emptyPodcasts="
          + (emptyText !== undefined))
        ctrl.setSearchType("artists")
        // Remove the Songs row ("daft punk") through its x button.
        const xbtn = win.matching(rows[0], item =>
          typeof item.clicked === "function" && item.name === "xmark")[0]
        win.require(xbtn !== undefined, "recent row has a remove button")
        const kids = rows[0].children
        const areaIdx = kids.findIndex(it => it.acceptedButtons !== undefined)
        console.log("##KV## recents.removeOnTop="
          + (areaIdx >= 0 && kids.indexOf(xbtn) > areaIdx))
        console.log("##KV## recents.rowCompact=" + (rows[0].height === 36))
        console.log("##KV## recents.rowsWrap="
          + (rows.length >= 4 && rows[3].x > rows[2].x
            && rows[3].y === rows[2].y && rows[2].width < rows[2].parent.width))
        xbtn.clicked()
        Qt.callLater(() => {
          try {
            console.log("##KV## recents.afterRemove="
              + ctrl.recentSearches.map(e => e.q).join("|"))
            win.require(ctrl.recentSearches.every(e => e.q !== "daft punk"),
              "the x removed the entry")
            // Submit the first tile (Artists "khruangbin") through
            // its activation entry (the MouseArea's one-line
            // target): the type must follow the entry.
            win.require(typeof tiles[0].activate === "function",
              "recent tile has an activation entry")
            tiles[0].activate()
            console.log("##KV## recents.submittedQuery=" + ctrl.searchQuery)
            console.log("##KV## recents.submittedType=" + ctrl.searchType)
            win.require(ctrl.searchQuery === "khruangbin"
              && ctrl.searchType === "artists",
              "tile submit re-runs its query in its recorded type")
            // Scoped clear: only the artists entries go.
            const clearBtn = win.matching(search,
              it => it.label === "Clear")[0]
            win.require(clearBtn !== undefined, "scoped clear button exists")
            clearBtn.clicked()
            const clearCall = win.lastCall("settingsSet")
            console.log("##KV## recents.afterScopedClear="
              + (clearCall !== null
                  ? clearCall.args.value.map(e => e.q).join("|") : ""))
            // Typing previews never record; a committed submit
            // and opening a result do.
            ctrl.editSearchQuery("typingpreview")
            ctrl.runSearch()
            console.log("##KV## recents.previewRecorded="
              + ctrl.recentSearches.some(e => e.q === "typingpreview"))
            ctrl.editSearchQuery("finalpick")
            ctrl.submitSearch()
            console.log("##KV## recents.committedRecorded="
              + (ctrl.recentSearches[0]?.q === "finalpick"))
            ctrl.editSearchQuery("openedpick")
            ctrl.runSearch()
            ctrl.page = "search"
            ctrl.activateItem({ kind: "track", id: "openedTrack1",
              title: "Opened" }, [])
            console.log("##KV## recents.openedRecorded="
              + (ctrl.recentSearches[0]?.q === "openedpick"))
            ctrl.setSearchType("all")
            console.log("##KV## recents.ok=true")
            // An explore landing fetched pre-verification (anon
            // namespace) is dropped when sign-in settles.
            ctrl.explorePage = ({ sections: [{ title: "", items: [] }] })
            ctrl.snapshot = ({})
            ctrl._onSnapshot({ authenticated: true,
              account: { state: "signedIn", authenticated: true } })
            console.log("##KV## explore.clearedOnSignIn="
              + (ctrl.explorePage === null))
          } catch (error) {
            console.log("##ERROR## " + error)
          }
          console.log("##DONE##")
        })
      } catch (error) {
        console.log("##ERROR## " + error)
        console.log("##DONE##")
      }
    }

    function require(condition, message) {
      if (!condition)
        throw new Error(message)
    }

    function headings(view) {
      const labels = win.matching(view, item => item.visible && item.font?.pixelSize === 34)
      win.require(labels.every(label => label.parent.height >= label.height),
        "heading containers must reserve the label height")
      const release = labels.find(label => label.text === "New albums & singles")
      const button = release?.parent.children.find(item => item.visible && item.label === "See all")
      if (view === explore)
        win.require(button && release.x + release.width <= button.x
          && button.x + button.width === release.parent.width, "See all sits beside the heading")
      return labels.map(label => label.text).join("|")
    }

    function checkDetails(header, expectedColumns) {
      const cells = win.matching(header, item => item.visible && item.column !== undefined)
      win.require(cells.map(cell => cell.label).join("|") === expectedColumns,
        "details header columns derive from the list's data (got "
        + cells.map(cell => cell.label).join("|") + ")")
      const list = header.parent
      const rows = () => win.matching(list, item => item.detailsMode === true)
      win.require(rows()[0].artistLineItem.visible === true,
        "the artist rides under the title, never a column")
      win.require(rows().every(row => row.siblings === list.sortedTracks
        && row._columns.year === true && row._columns.duration === true
        && row._columns.streams === false),
        "rows derive the same columns from their sibling list")
      win.require(rows().map(row => row.modelData.title).join("|") === "Zulu|Alpha", "loaded order")
      console.log("##KV## list.activeBgPresent=" + (win.matching(rows()[0],
        it => it.objectName === "trackRowActiveBg").length > 0))
      const hp = rows()[0].hoverPlayButtonItem
      console.log("##KV## list.hoverPlayRect=" + (hp !== null
        && hp.width === 48 && hp.x === -8
        && hp.height === rows()[0].implicitHeight))
      console.log("##KV## list.hoverPlayCursor=" + (hp !== null && win.matching(hp,
        it => it.acceptedButtons !== undefined
          && it.cursorShape === Qt.PointingHandCursor).length > 0))
      console.log("##KV## list.hoverPlayFadedOut=" + (hp !== null
        && hp.visible === true && hp.opacity === 0 && hp.enabled === false))
      rows()[0].selectRequested(0)

      cells.find(cell => cell.column === "title").requested("title")
      win.require(rows().map(row => row.modelData.title).join("|") === "Alpha|Zulu", "ascending sort")
      win.require(!rows()[0].selected && rows()[1].selected, "selection follows the track")
      cells.find(cell => cell.column === "title").requested("title")
      win.require(rows().map(row => row.modelData.title).join("|") === "Zulu|Alpha", "descending sort")

      cells.find(cell => cell.column === "year").requested("year")
      win.require(list.sortColumn === "year" && !list.sortDescending
        && rows().map(row => row.modelData.title).join("|") === "Alpha|Zulu", "numeric Year sort")
      cells.find(cell => cell.column === "index").requested("index")
      win.require(list.sortColumn === "" && rows().map(row => row.modelData.title).join("|")
        === "Zulu|Alpha", "index restores backend order")
    }

    FrameAnimation {
      id: frame

      running: true
      onTriggered: {
        const exploreHeaders = win.matching(explore,
          item => item.visible && item.objectName === "detailsHeader")
        const searchHeaders = win.matching(search,
          item => item.visible && item.objectName === "detailsHeader")
        if (exploreHeaders.length < 2 || searchHeaders.length < 1
            || !ctrl.trackListMetadata.fixtureAlp1)
          return

        frame.stop()
        try {
          console.log("##KV## explore.headings=" + win.headings(explore))
          console.log("##KV## search.headings=" + win.headings(search))
          win.require(exploreHeaders.length === 2 && searchHeaders.length === 1,
            "only track shelves get a details header")
          win.checkDetails(exploreHeaders[0], "#|Title|Album|Year|Duration")
          const rows = win.matching(exploreHeaders[0].parent, item => item.detailsMode === true)
          win.require(rows[0].modelData.album === "Zulu Album" && rows[0].modelData.year === 2023
            && rows[0].durationTextItem.text === "1:00"
            && rows[1].modelData.album === "Alpha Album" && rows[1].modelData.year === 2022
            && rows[1].durationTextItem.text === "3:05" && ctrl.metadataRequests === 2,
            "Explore fills missing track metadata and keeps the shelf's year and duration")
          win.require(exploreHeaders[1].parent.sortColumn === "", "sorting is isolated to one shelf")
          win.checkDetails(searchHeaders[0], "#|Title|Year|Duration")
          console.log("##KV## details.ok=true")
          // Feat-artist segments: every credited artist with an
          // id is independently clickable (search rows included).
          const featComp = Qt.createComponent(
            Qt.resolvedUrl("common/music/ArtistLine.qml"))
          const featLine = featComp.createObject(win.contentItem,
            { controller: ctrl, width: 400, x: 0, y: 860 })
          featLine.track = { artist: "A One, B Two",
            artistId: "UC1111111111111111111111",
            artists: [{ name: "A One", id: "UC1111111111111111111111" },
                      { name: "B Two", id: "" }] }
          console.log("##KV## feat.segments="
            + featLine.segments.map(s => s.name + ":"
              + (s.id !== "" ? "linked" : "plain")).join("|"))
          console.log("##KV## feat.plainClickable=" + (win.matching(
            featLine, it => it.enabled === true
              && typeof it.clicked === "function").length >= 2))
          featLine.marqueeOnHover = true
          featLine._scrollX = -20
          console.log("##KV## feat.segRowShiftedLeft=" + (win.matching(
            featLine, it => it.x === -20).length > 0))
          ctrl.openArtistByName("B Two")
          console.log("##KV## feat.pageAfterFeatClick=" + ctrl.page)
          ctrl.page = "home"
          console.log("##KV## list.rowToolTips=" + win.matching(
            rows[0], it => it.anchorItem !== undefined).length)
          // Home mood chips: tap re-browses with params; the
          // selected chip leaves via deselectParams.
          let chips = win.matching(home,
            item => item.objectName === "homeMoodChip")
          win.require(chips.length === 3, "home pill plus mood chips render")
          win.require(chips[0].chipData.title === "Home",
            "the Home pill is first")
          console.log("##KV## chips.scaledWider=" + (chips[1].width
            > chips[1].labelItem.implicitWidth + 16))
          console.log("##KV## chips.boldLabels="
            + (chips.every(c => c.labelItem.font.bold === true)))
          console.log("##KV## chips.textScales="
            + chips.every(c => c.labelItem.font.pixelSize
              === Math.round(Ui.fontS * home.chipWidthScale)))
          console.log("##KV## chips.blackWeight="
            + (chips[1].labelItem.font.weight === Font.Black))
          console.log("##KV## chips.evenPadding="
            + ((chips[1].implicitHeight - chips[1].labelItem.implicitHeight)
              < (chips[1].implicitWidth - chips[1].labelItem.implicitWidth)))
          let homeBrowse = ctrl.probeCalls.filter(
            c => c.cmd === "browse" && c.args.kind === "home")
          chips[2].activated()
          homeBrowse = ctrl.probeCalls.filter(
            c => c.cmd === "browse" && c.args.kind === "home")
          console.log("##KV## chips.deselectParams="
            + homeBrowse[homeBrowse.length - 1].args.params)
          console.log("##KV## chips.selAfterDeselect="
            + (ctrl.homeInfo.chips ?? []).map(
                c => c.selected === true).join("|"))
          chips = win.matching(home,
            item => item.objectName === "homeMoodChip")
          chips[1].activated()
          homeBrowse = ctrl.probeCalls.filter(
            c => c.cmd === "browse" && c.args.kind === "home")
          console.log("##KV## chips.selectParams="
            + homeBrowse[homeBrowse.length - 1].args.params)
          console.log("##KV## chips.selAfterSelect="
            + (ctrl.homeInfo.chips ?? []).map(
                c => c.selected === true).join("|"))
          chips = win.matching(home,
            item => item.objectName === "homeMoodChip")
          chips[0].activated()
          homeBrowse = ctrl.probeCalls.filter(
            c => c.cmd === "browse" && c.args.kind === "home")
          console.log("##KV## chips.homeParams=["
            + String(homeBrowse[homeBrowse.length - 1].args.params ?? "")
            + "]")
          // Card text overflow: the long title rides at natural
          // width past its strip (hover scrolls it; at rest x=0),
          // the short one fits untouched.
          const cards = win.matching(explore,
            item => item.titleTextItem !== undefined && item.subtitleTextItem !== undefined)
          const longCard = cards.find(c => String(c.titleTextItem.text ?? "").startsWith("A very long"))
          const shortCard = cards.find(c => String(c.titleTextItem.text ?? "") === "An album")
          win.require(longCard !== undefined && shortCard !== undefined,
            "both overflow fixture cards render")
          console.log("##KV## card.longOverflow="
            + (longCard.titleTextItem.implicitWidth > longCard.titleTextItem.parent.width))
          console.log("##KV## card.longX=" + longCard.titleTextItem.x)
          console.log("##KV## card.shortFits="
            + (shortCard.titleTextItem.implicitWidth <= shortCard.titleTextItem.parent.width))
          // Marquee cycle shape: hold, ease-in, linear, ease-out,
          // hold, and back — pause/ease structure on the long card.
          const marquee = longCard.titleTextItem.resources.find(
            it => it.loops !== undefined)
          const seg = marquee !== undefined ? marquee.animations : []
          console.log("##KV## card.marqueeProfileOk="
            + (seg.length === 8
              && seg[0].duration === 300
              && seg[1].easing.type === Easing.InQuad
              && seg[2].easing.type === Easing.Linear
              && seg[3].easing.type === Easing.OutQuad
              && seg[4].duration === 300
              && seg[5].easing.type === Easing.InQuad
              && seg[6].easing.type === Easing.Linear
              && seg[7].easing.type === Easing.OutQuad))
          win.checkMenu()
          win.checkSearchActivation()
          // Wheel plumbing in All mode: the boost handler resolves
          // to the visible All flickable and moves it.
          const boost = search.wheelBoostItem
          const target = win.matching(search,
            it => it.objectName === "searchAllFlick")[0]
          win.require(boost !== null && boost !== undefined
            && target !== undefined, "wheel boost and flickable found")
          console.log("##KV## wheel.targetIsAllFlick="
            + (boost.scrollTarget === target))
          target.contentHeight = 2000
          boost.scrollBy(0, 0, -300, 0, true)
          console.log("##KV## wheel.scrolledY=" + Math.round(target.contentY))
          const dd2 = win.matching(search, it =>
            it.title === "Suggestions" && it.entries !== undefined)[0]
          console.log("##KV## wheel.fallthrough="
            + (dd2 !== undefined && dd2.wheelFallthrough === true))
          win.checkSuggest()
          win.checkPodcastEpisode()
          // Recents landing: empty query, no finished search.
          ctrl.searchDone = false
          Qt.callLater(win.checkRecents)
          return
        } catch (error) {
          console.log("##ERROR## " + error)
        }
        console.log("##DONE##")
      }
    }
  }
}
