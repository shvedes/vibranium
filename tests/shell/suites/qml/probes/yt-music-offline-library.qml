pragma ComponentBehavior: Bound

import QtQuick
import Quickshell
import qs.features.apps.ytMusic

ShellRoot {
  YtMusicBackend { id: transport }
  YtMusicController { id: ctrl; backend: transport }

  Window {
    id: win

    width: 1140
    height: 760
    visible: true

    property int phase: 0
    property Item progressBar: null
    property Item downloadButton: null
    property int initialReads: 0

    function named(item, name) {
      if (item === null) return null
      if (item.objectName === name) return item
      for (const child of item.children) {
        const match = win.named(child, name)
        if (match !== null) return match
      }
      return null
    }

    function verify(value, message) {
      if (!value) {
        frames.stop()
        console.log("##ERROR## " + message)
        console.log("##DONE##")
      }
      return value
    }

    function call(command, args, success) {
      transport.call(command, args, success, error => win.verify(false, command + " failed: " + error?.message))
    }

    Loader {
      id: loader

      anchors.fill: parent

      function show(file) {
        loader.setSource(Qt.resolvedUrl("features/apps/ytMusic/" + file), { controller: ctrl })
      }
    }

    Component.onCompleted: {
      ctrl.setPage("downloads")
      loader.show("DownloadsPanel.qml")
    }

    FrameAnimation {
      id: frames

      running: true
      onTriggered: {
        if (!transport.ready) return
        if (win.phase === 0) {
          const bar = win.named(loader.item, "downloadRowProgress")
          const batch = win.named(loader.item, "downloadBatchProgress")
          if (!bar || !bar.visible || !batch?.visible) return
          win.progressBar = bar
          win.phase = 1
          win.call("fakeCounts", {}, counts => {
            win.initialReads = counts.downloads
            win.call("fakeDownloadProgress", { trackId: "fake-active-1", progress: 0.73 }, () => {})
          })
        } else if (win.phase === 1 && win.progressBar?.value === 73) {
          win.phase = 2
          win.call("fakeCounts", {}, counts => {
            if (!win.verify(counts.downloads === win.initialReads
                && win.progressBar === win.named(loader.item, "downloadRowProgress")
                && win.named(loader.item, "downloadBatchProgress").value > 0,
                "same-count progress must update the visible bars with no new read")) return
            console.log("##KV## downloads.progress=true")
            ctrl.setPage("local")
            loader.show("LocalLibraryPage.qml")
          })
        } else if (win.phase === 2 && !ctrl.localLoading && ctrl.localPage?.view === "home") {
          // Dynamic landing: album cards live on the home page now
          // (no filter chips); drill in through the card itself.
          const albumsSection = (ctrl.localPage.sections ?? []).find(
            section => section.title === "Albums")
          const album = albumsSection?.items?.[0]
          if (!win.verify(album !== undefined && album !== null,
              "the home landing must show album cards")) return
          win.phase = 3
          ctrl.activateItem(album, albumsSection.items)
        } else if (win.phase === 3 && !ctrl.localLoading && ctrl.localPage?.view === "album") {
          const song = ctrl.localPage.sections[0].items[0]
          if (!win.verify(song.id === "local:fixture" && ctrl.localCanGoBack,
              "local album must display its song and have a back destination")) return
          win.phase = 4
          ctrl.playTracks([song], 0)
          win.call("fakeLastPayload", {}, result => {
            if (!win.verify(result.play[0]?.id === song.id && result.play[0]?.path === song.path
                && result.play[0]?.offline === true, "local playback must send the complete track")) return
            ctrl.backLocalLibrary()
          })
        } else if (win.phase === 4 && !ctrl.localLoading && ctrl.localPage?.view === "home") {
          win.phase = 5
          win.call("fakeLocalRequests", {}, result => {
            const album = result.requests.find(entry => entry.view === "album")
            if (!win.verify(album?.target === "local-album:fixture" && typeof album.id === "number",
                "album requests must send target and preserve the numeric envelope id")) return
            const reads = result.requests.length
            ctrl.rescanLocalLibrary()
            win.initialReads = reads
            win.phase = 6
          })
        } else if (win.phase === 6 && !ctrl.localLoading && !ctrl.localSummary.scanning) {
          win.phase = 7
          win.call("fakeLocalRequests", {}, result => {
            if (!win.verify(result.requests.length > win.initialReads,
                "localLibraryChanged must refresh the current view")) return
            console.log("##KV## local.navigation=true")
            win.phase = 8
            ctrl.openItem({ kind: "album", id: "MPREfake-album",
              title: "Fake Album" })
            loader.show("DetailPage.qml")
          })
        } else if (win.phase === 8 && !ctrl.detailLoading
            && ctrl.detailSections.length > 0) {
          // WP-36: the detail Download button starts plain, then
          // follows collections[browseId] live (no panel refetch:
          // the downloads page is not visible in this phase).
          const button = win.named(loader.item, "collectionDownloadButton")
          if (!win.verify(button !== null && button.label === "Download"
              && button.enabled, "collection button starts as Download")) return
          win.downloadButton = button
          win.phase = 9
          button.clicked()
        } else if (win.phase === 9
            && win.downloadButton?.label === "Downloading 0/2") {
          if (!win.verify(!win.downloadButton.live
              && win.downloadButton.iconSpinning
              && ctrl.collectionDownload("MPREfake-album")?.total === 2,
              "preparing/running collection binds counts and disables")) return
          win.phase = 10
          win.call("fakeFinishDownload", { trackId: "MPREfake-album-track-1" },
            () => {})
        } else if (win.phase === 10
            && win.downloadButton?.label === "Downloading 1/2") {
          win.phase = 11
          win.call("fakeFinishDownload", { trackId: "MPREfake-album-track-2" },
            () => {})
        } else if (win.phase === 11
            && win.downloadButton?.label === "Downloaded") {
          const entry = ctrl.collectionDownload("MPREfake-album")
          if (!win.verify(win.downloadButton.icon === "check"
              && win.downloadButton.enabled && entry.total === 2
              && entry.finished === 2 && entry.failed === 0
              && entry.running === false && entry.progress === 1,
              "finished collection shows Downloaded with live counts")) return
          win.phase = 12
          ctrl.openItem({ kind: "artist", id: "UCfake-artist",
            title: "Fake Artist" })
        } else if (win.phase === 12 && !ctrl.detailLoading
            && ctrl.detailSections.length > 0
            && String(ctrl.detailItem?.id ?? "") === "UCfake-artist") {
          const button = win.named(loader.item, "collectionDownloadButton")
          if (!win.verify(button !== null && button.label === "Download",
              "a collection with no entry keeps the plain Download label")) return
          win.downloadButton = button
          win.phase = 13
          win.call("fakeBeginCollection", { browseId: "UCfake-artist" }, () => {})
        } else if (win.phase === 13
            && win.downloadButton?.label === "Preparing…") {
          if (!win.verify(!win.downloadButton.live
              && win.downloadButton.iconSpinning,
              "preparing collection spins and disables the button")) return
          frames.stop()
          console.log("##KV## collections.download=true")
          console.log("##DONE##")
        }
      }
    }
  }
}
