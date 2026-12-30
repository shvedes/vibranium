pragma ComponentBehavior: Bound

import QtQml
import "YtMusicDownloads.js" as Downloads

// The download state machine for YtMusicController.
//
// Ownership: this object is the single writer of downloadCounts,
// downloadBatch, downloadCollections, downloadChanges, the four job
// lists, doneDownloadsTotal, downloadsLoading/Visible, and the private
// active/live/toast sets. The controller aliases these properties so
// every surface binds to the same facts through one owner; the
// downloads{} reply and downloadsChanged event are the only external
// inputs, and the controller forwards both here.
//
// Lifecycle: the backend IPC goes through controller._call, toasts
// through controller.notify, and the settle callback through
// controller._settleDone. Incrementing _downloadsSeq on destruction
// retires any window still in flight when the controller unloads.
//
// Completion edges: singles announce by title when their job lands;
// explicit multi-track calls announce once when the whole set
// settles; collection batches announce from the collections
// transition (never per track). All three suppress while any
// collection is preparing/running so the batch toast covers them.
QtObject {
  id: root

  required property var controller

  // The snapshot owns row membership. Patch progress independently
  // so a download event can update a delegate without rebuilding
  // the list.
  property var downloadCounts: ({ queued: 0, active: 0, done: 0, failed: 0 })

  // Is a download of this track queued or transferring right now?
  // Fed by downloads{} replies AND downloadsChanged patches on
  // every surface (the job lists only refresh while the Downloads
  // page is open, which starved the player/sidebar indication).
  property var _downloadActiveIds: ({})

  // Live downloaded set: seeded from downloads{} done windows and
  // maintained from downloadsChanged patches, so rows flip to the
  // downloaded indicator the moment their track lands on disk -
  // no page reopen. Browse annotations (`downloaded`/`local` on the
  // item itself) remain the at-load source; this covers live
  // completions while a page is open.
  property var _downloadedLive: ({})

  property var downloadBatch: ({})
  // Per-collection download progress, keyed by browse id:
  // {total, finished, failed, preparing, running, progress}. The
  // backend owns the counts (finished includes already-downloaded
  // songs); the whole map is replaced whenever a downloads{} reply
  // or downloadsChanged event carries it, so surfaces bind to live
  // values with no refetch. A payload without the field (older
  // backend) leaves the map untouched.
  property var downloadCollections: ({})
  property var downloadChanges: ({})
  property var activeDownloads: []
  property var queuedDownloads: []
  property var failedDownloads: []
  property var doneDownloads: []
  property int doneDownloadsTotal: 0
  property bool downloadsLoading: false
  property bool downloadsVisible: false
  property int _downloadsSeq: 0
  property int _downloadRevision: 0

  // Completion-toast bookkeeping: singles announce by title when
  // their job lands; explicit multi-track calls announce once when
  // the whole set settles; collection batches announce from the
  // collections transition in _applyCollections (never per track).
  property var _singleDoneWait: ({})
  property var _batchWait: null

  Component.onDestruction: root._downloadsSeq++

  // --- queries ----------------------------------------------------------------

  function isTrackDownloaded(track) {
    if (track === null || track === undefined) return false
    if (track.downloaded === true || track.local === true) return true
    const id = String(track.id ?? "")
    return id !== "" && root._downloadedLive[id] === true
  }

  function downloadActive(trackId) {
    const id = String(trackId ?? "")
    if (id === "") return false
    if (root._downloadActiveIds[id] === true) return true
    return Downloads.activeInLists(id, [root.activeDownloads, root.queuedDownloads])
  }

  // Live progress for one collection browse id, or null when the
  // backend has no entry (this collection was not downloaded).
  function collectionDownload(browseId) {
    const entry = root.downloadCollections[String(browseId ?? "")]
    return entry !== null && entry !== undefined
      && typeof entry === "object" ? entry : null
  }

  // --- actions ----------------------------------------------------------------

  function downloadTracks(tracks, onDone) {
    const list = Array.isArray(tracks) ? tracks
      : (tracks !== null && tracks !== undefined ? [tracks] : [])
    const payload = []
    for (let i = 0; i < list.length; i++) {
      if (String(list[i].id ?? "") !== "") payload.push(list[i])
    }
    if (payload.length === 0) {
      root.controller._settleDone(onDone, null,
        { code: "invalid-argument", message: "No playable track to download" })
      return
    }
    // Register completion expectations before the call so the
    // downloadsChanged done-edge finds them.
    if (payload.length === 1) {
      const one = Object.assign({}, root._singleDoneWait)
      one[String(payload[0].id)] = String(payload[0].title ?? "")
      root._singleDoneWait = one
    } else {
      const ids = {}
      for (let i = 0; i < payload.length; i++)
        ids[String(payload[i].id)] = false
      root._batchWait = { ids: ids, finished: 0, failed: 0 }
    }
    root.controller._call("download", { tracks: payload }, function(result) {
      root.controller.notify(payload.length === 1
        ? "Downloading \"" + String(payload[0].title ?? "") + "\""
        : Downloads.summary(result), "download")
      root.controller._settleDone(onDone, result, null)
    }, function(error) { root.controller._settleDone(onDone, null, error) })
  }

  function downloadCollection(kind, browseId, onDone) {
    const id = String(browseId ?? "")
    if (id === "") {
      root.controller._settleDone(onDone, null,
        { code: "invalid-argument", message: "No collection to download" })
      return
    }
    // Optimistic preparing entry: the backend emits its own
    // beginCollection event, but the button must answer the click at
    // once. The first collections-carrying event replaces this
    // wholesale; a failure before any event drops it again below.
    const previous = root.collectionDownload(id) ?? ({})
    const optimistic = Object.assign({}, root.downloadCollections)
    optimistic[id] = Object.assign({}, previous, {
      total: Downloads.num(previous.total, 0),
      finished: Downloads.num(previous.finished, 0),
      failed: Downloads.num(previous.failed, 0),
      preparing: true,
      running: true,
      progress: Downloads.num(previous.progress, 0)
    })
    root.downloadCollections = optimistic
    root.controller._call("downloadCollection",
      { kind: String(kind ?? "playlist"), browseId: id }, function(result) {
        const queued = Downloads.num(result?.queued, 0)
        root.controller.notify(queued > 0
          ? "Downloading " + queued + " track" + (queued === 1 ? "" : "s")
          : Downloads.summary(result), "download")
        root.controller._settleDone(onDone, result, null)
      }, function(error) {
        const current = root.collectionDownload(id)
        if (current !== null && current.preparing === true
            && Downloads.num(current.total, 0) === 0) {
          const next = Object.assign({}, root.downloadCollections)
          delete next[id]
          root.downloadCollections = next
        }
        root.controller._settleDone(onDone, null, error)
      })
  }

  // One job by trackId; trackId "" (or absent) cancels every
  // active and queued job.
  function cancelDownload(trackId, onDone) {
    const tid = String(trackId ?? "")
    root.controller._call("downloadCancel", tid !== "" ? { trackId: tid } : {},
      function(result) {
        root.controller.notify(tid !== "" ? "Download cancelled" : "All downloads cancelled")
        root.controller._settleDone(onDone, result, null)
      }, function(error) { root.controller._settleDone(onDone, null, error) })
  }

  function removeDownload(trackId, deleteFile, onDone) {
    const tid = String(trackId ?? "")
    if (tid === "") {
      root.controller._settleDone(onDone, null,
        { code: "invalid-argument", message: "No download to remove" })
      return
    }
    root.controller._call("downloadRemove",
      { trackId: tid, deleteFile: deleteFile === true }, function(result) {
        if (root._downloadedLive[tid] === true) {
          const live = Object.assign({}, root._downloadedLive)
          delete live[tid]
          root._downloadedLive = live
        }
        root.controller.notify("Download removed")
        root.controller._settleDone(onDone, result, null)
      }, function(error) { root.controller._settleDone(onDone, null, error) })
  }

  function retryDownload(trackId) {
    root.controller._call("downloadRetry", trackId ? { trackId } : {}, null, null)
  }

  function clearFinishedDownloads() {
    root.controller._call("downloadsClear", { what: "done" }, function() {
      root._downloadedLive = ({})
    }, null)
  }

  // --- backend replies --------------------------------------------------------

  function loadDownloads() {
    root._loadDownloadsWindow(0, false)
  }

  function loadMoreDownloads() {
    if (root.downloadsLoading) return
    if (root.doneDownloads.length >= root.doneDownloadsTotal) return
    root._loadDownloadsWindow(root.doneDownloads.length, true)
  }

  function _applyCollections(collections) {
    if (collections === null || collections === undefined
        || typeof collections !== "object") return
    // Batch completion edge: a collection that was preparing/
    // running and no longer is announces once, with its finished
    // count - never per track.
    const prev = root.downloadCollections ?? ({})
    for (const id of Object.keys(prev)) {
      const was = prev[id]
      if (was === null || typeof was !== "object") continue
      if (was.preparing !== true && was.running !== true) continue
      const now = collections[id]
      if (now !== null && now !== undefined && typeof now === "object"
          && (now.preparing === true || now.running === true)) continue
      const fin = Number(now?.finished ?? was.finished ?? 0) || 0
      const fail = Number(now?.failed ?? was.failed ?? 0) || 0
      if (fin > 0)
        root.controller.notify(Downloads.batchToast(fin, fail), "check")
    }
    root.downloadCollections = collections
  }

  function _loadDownloadsWindow(offset, append) {
    const seq = ++root._downloadsSeq
    const revision = root._downloadRevision
    root.downloadsLoading = true
    root.controller._call("downloads", { offset: offset, limit: 100 }, function(result) {
      if (seq !== root._downloadsSeq) return
      root.downloadsLoading = false
      const reply = result ?? ({})
      if (root._downloadRevision === revision) {
        root.downloadChanges = ({})
        root.downloadBatch = reply.batch ?? ({})
        if (reply.counts)
          root.downloadCounts = Downloads.countsOf(reply.counts, root.downloadCounts)
        root._applyCollections(reply.collections)
      }
      if (Array.isArray(reply.active)) root.activeDownloads = reply.active
      if (Array.isArray(reply.queued)) root.queuedDownloads = reply.queued
      root._downloadActiveIds = Downloads.activeIdsFromLists([reply.active, reply.queued])
      const doneReply = reply.done !== null && reply.done !== undefined
        && typeof reply.done === "object" ? reply.done : null
      const doneItems = doneReply !== null && Array.isArray(doneReply.items)
        ? doneReply.items : []
      const live = Downloads.downloadedLiveFromItems(doneItems, root._downloadedLive)
      if (live !== null) root._downloadedLive = live
      if (Array.isArray(reply.failed)) root.failedDownloads = reply.failed
      root.doneDownloadsTotal = doneReply !== null
        ? Downloads.num(doneReply.total, doneItems.length) : doneItems.length
      root.doneDownloads = append
        ? Downloads.mergeDoneItems(root.doneDownloads, doneItems)
        : doneItems
      // A failed window keeps the last lists: the action paths above
      // surface their own errors, and a stale panel beats an empty one.
    }, function() {
      if (seq !== root._downloadsSeq) return
      root.downloadsLoading = false
    })
  }

  function _onDownloadsChanged(event) {
    root._downloadRevision++
    const previous = root.downloadCounts
    const counts = event.counts ? Downloads.countsOf(event.counts, previous) : previous
    const changedCounts = Downloads.countsChanged(previous, counts)
    root.downloadCounts = counts
    root.downloadBatch = event.batch ?? root.downloadBatch
    // Collections update on every surface (the detail header's
    // Download button), not only while the downloads page is shown.
    // Completion toasts: singles by title, explicit batches once
    // fully settled, collection tracks suppressed while any
    // collection runs (its transition toast covers the batch).
    {
      const anyRunning = Downloads.anyCollectionRunning(root.downloadCollections)
      let singles = null
      let batch = root._batchWait
      let batchDirty = false
      for (const change of event.changed ?? []) {
        const tid = String(change?.trackId ?? "")
        const st = String(change?.state ?? "")
        if (tid === "" || (st !== "done" && st !== "failed")) continue
        // Live downloaded set first (rows flip their indicator now,
        // including explicit batches whose branch continues below).
        if (st === "done") {
          const live = Object.assign({}, root._downloadedLive)
          live[tid] = true
          root._downloadedLive = live
        } else if (root._downloadedLive[tid] === true) {
          const live = Object.assign({}, root._downloadedLive)
          delete live[tid]
          root._downloadedLive = live
        }
        if (batch !== null && batch.ids[tid] === false) {
          batch.ids[tid] = st
          if (st === "done") batch.finished++
          else batch.failed++
          batchDirty = true
          continue
        }
        if (root._singleDoneWait[tid] !== undefined) {
          if (singles === null)
            singles = Object.assign({}, root._singleDoneWait)
          const title = singles[tid]
          delete singles[tid]
          if (st === "done" && !anyRunning)
            root.controller.notify(title !== ""
              ? "Downloaded \"" + title + "\""
              : "Download finished", "check")
        } else if (st === "done" && !anyRunning) {
          // A job we did not register this session (retry from the
          // downloads page, restart mid-flight): announce generically.
          root.controller.notify("Download finished", "check")
        }
        // The playing track just landed in the index: refresh the
        // snapshot now so the panel checkmark flips immediately
        // (backend also republishes; harmless if it already did).
        const currentTrack = root.controller.currentTrack
        if (st === "done" && currentTrack !== null
            && String(currentTrack.id ?? "") === tid)
          root.controller.requestSnapshot()
      }
      if (singles !== null) root._singleDoneWait = singles
      if (batch !== null && batch._settled !== true
          && Object.values(batch.ids).every(v => v !== false)) {
        batch._settled = true
        root._batchWait = null
        if (batch.finished > 0)
          root.controller.notify(Downloads.batchToast(batch.finished, batch.failed), "check")
      } else if (batchDirty) {
        root._batchWait = batch
      }
    }
    root._applyCollections(event.collections)
    // Active-set tracking on every surface (see downloadActive).
    const activePatch = Downloads.activeSetPatch(root._downloadActiveIds, event.changed)
    if (activePatch !== null) root._downloadActiveIds = activePatch
    if (!root.downloadsVisible) return
    root.downloadChanges = Downloads.panelPatches(
      root.downloadChanges, event.changed, changedCounts)
    if (changedCounts) root.loadDownloads()
  }
}
