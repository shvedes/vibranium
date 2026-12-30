pragma ComponentBehavior: Bound

import QtQml

// Queue window state and queue actions for YtMusicController.
//
// Ownership: this object is the single writer of queueEntries,
// queueLength, _queueOffset, queueLoading, queueVisible,
// _queueRevisionLoaded, queuePanelOpen and the panel preference
// projections. The controller aliases these properties so QueuePanel,
// the playback bar and session restore bind to the same facts through
// one owner; `queueWindow` replies gated by _gate("queue") and
// snapshot queueRevision changes (forwarded by the controller) are the
// external inputs.
//
// Lifecycle: IPC goes through controller._call, errors through
// controller._fail, toasts through controller.notify, and settings
// writes through controller.setSetting.
QtObject {
  id: queue

  required property var controller

  // --- queue ------------------------------------------------------------------
  //
  // Queue entries come from the queueWindow{offset,limit} reply
  // {entries:[{entryId,track}], revision, length}; the snapshot's
  // queueRevision is the freshness edge while the page is shown.

  property var queueEntries: []
  property int queueLength: -1
  property int _queueOffset: 0
  property bool queueLoading: false
  property bool queueVisible: false
  property double _queueRevisionLoaded: -1
  readonly property bool queueHasMore: queueLength >= 0 && _queueOffset < queueLength
  // The queue lives in the window's right sidebar panel (toggled
  // from the playback bar), not on a page: queueVisible tracks the
  // panel, and opening it refreshes the window. The panel follows
  // the mpd-player pattern exactly: visibility is persisted intent
  // (settings.queuePanelShown + queuePanelWidth), the window owns
  // the effective shown state (forced hidden when too narrow,
  // peeking strip when closed) and reports it back through
  // noteQueueVisible; queuePanelOpen is that effective mirror.
  property bool queuePanelOpen: false
  readonly property bool queuePanelPref: controller.settings.queuePanelShown === true
  readonly property int queuePanelWidthSetting: {
    const w = Number(controller.settings.queuePanelWidth) || 360
    return Math.max(360, Math.min(560, w))
  }

  function noteQueueVisible(on) {
    const shown = on === true
    if (queue.queueVisible === shown && queue.queuePanelOpen === shown)
      return
    queue.queueVisible = shown
    queue.queuePanelOpen = shown
    if (shown) queue.loadQueue()
  }

  function toggleQueuePanel() {
    controller.setSetting("queuePanelShown", !queue.queuePanelPref)
  }

  function closeQueuePanel() {
    if (!queue.queuePanelPref) return
    controller.setSetting("queuePanelShown", false)
  }

  function loadQueue() {
    queue._loadQueueWindow(0, true)
  }

  function loadMoreQueue() {
    if (queue.queueLoading) return
    if (!queue.queueHasMore) return
    queue._loadQueueWindow(queue._queueOffset, false)
  }

  function _trimQueue(entries) {
    if (entries.length <= controller.queueResidentLimit) return entries
    const current = controller.currentEntryId
    const out = entries.slice()
    let i = 0
    while (out.length > controller.queueResidentLimit && i < out.length) {
      if (String(out[i].entryId ?? "") !== current) {
        out.splice(i, 1)
      } else {
        i++
      }
    }
    return out
  }

  function _loadQueueWindow(offset, replace) {
    const token = controller._gate("queue")
    queue.queueLoading = true
    controller._call("queueWindow", { offset: offset, limit: 200 },
      function(result) {
        if (!controller._gateOk(token)) return
        queue.queueLoading = false
        const revision = Number(result.revision ?? controller.snapshot.queueRevision ?? -1)
        if (!replace && queue._queueRevisionLoaded !== revision) {
          queue.loadQueue()
          return
        }
        const start = Number(result.offset ?? offset)
        const entries = Array.isArray(result.entries) ? result.entries.map((entry, index) =>
          Object.assign({}, entry, { queueIndex: start + index })) : []
        queue._queueOffset = start + entries.length
        if (replace || offset === 0) {
          queue.queueEntries = queue._trimQueue(entries)
        } else {
          const seen = ({})
          for (let i = 0; i < queue.queueEntries.length; i++)
            seen[String(queue.queueEntries[i].entryId ?? "")] = true
          const merged = queue.queueEntries.slice()
          for (let j = 0; j < entries.length; j++) {
            const key = String(entries[j].entryId ?? "")
            if (seen[key] === true) continue
            seen[key] = true
            merged.push(entries[j])
          }
          queue.queueEntries = queue._trimQueue(merged)
        }
        queue._queueRevisionLoaded = revision
        queue.queueLength = Number(result.length ?? entries.length)
      },
      function(error) {
        if (!controller._gateOk(token)) return
        queue.queueLoading = false
        controller._fail(error)
      })
  }

  function playQueueEntry(entryId) {
    if (!controller._playbackAllowed()) return
    controller._call("playQueueEntry", { entryId: String(entryId ?? "") },
      function() { }, null)
  }

  function addToQueue(track) {
    if (!controller._queueable(track)) return
    controller._call("queueAppend", { track: controller._trackPayload(track) },
      function() {
        controller.notify("Added to queue")
        if (queue.queueVisible) queue.loadQueue()
      }, null)
  }

  function playNext(track) {
    if (!controller._queueable(track)) return
    controller._call("queuePlayNext", { track: controller._trackPayload(track) },
      function() {
        controller.notify("Playing next")
        if (queue.queueVisible) queue.loadQueue()
      }, null)
  }

  // Play a collection card replaces the queue (playDetail's IPC);
  // append queues it behind the current queue without disturbing
  // playback (the card menu's Add to queue).
  function playCollectionItem(item, append) {
    if (item === null || item === undefined || controller.collectionLoading) return
    if (append !== true && !controller._playbackAllowed()) return
    const browseId = String(item.id ?? "")
    if (browseId === "") return
    controller.collectionLoading = true
    const args = { kind: String(item.kind ?? "playlist"), browseId: browseId }
    if (append === true) args.mode = "append"
    controller._call("playCollection", args,
      function(result) {
        if (append === true) {
          controller.collectionLoading = false
          controller.notify("Added to queue")
          if (queue.queueVisible) queue.loadQueue()
        } else {
          controller._acceptPlayAction(args.kind, browseId, result)
        }
      },
      controller._failPlayAction)
  }

  function removeQueueEntry(entryId) {
    controller._call("queueRemove", { entryId: String(entryId ?? "") },
      function() { if (queue.queueVisible) queue.loadQueue() }, null)
  }

  function moveQueueEntry(entryId, toIndex, localToIndex) {
    // Optimistic local reorder, same turn as the engine's drop:
    // the cancel edge would otherwise paint the dragged entry
    // back at its origin slot until the backend reply reloads
    // the window (the flash on release). The reload below
    // replaces this with the server's order; a failure resyncs
    // the same way instead of leaving the optimistic order.
    const entries = queue.queueEntries.slice()
    const from = entries.findIndex(function(e) {
      return String(e.entryId ?? "") === String(entryId ?? "")
    })
    if (from >= 0) {
      let to = localToIndex !== null && localToIndex !== undefined
        ? Math.round(Number(localToIndex)) : -1
      if (to < 0) {
        const global = Math.round(Number(toIndex) || 0)
        to = entries.findIndex(function(e) {
          return Number(e.queueIndex ?? -999) === global
        })
      }
      if (to >= 0 && to < entries.length && to !== from) {
        const moved = entries.splice(from, 1)[0]
        entries.splice(to, 0, moved)
        queue.queueEntries = entries
      }
    }
    controller._call("queueMove", {
      entryId: String(entryId ?? ""),
      toIndex: Math.max(0, Math.round(Number(toIndex) || 0)),
      revision: queue._queueRevisionLoaded
    }, function() { if (queue.queueVisible) queue.loadQueue() },
    function(error) {
      if (queue.queueVisible) queue.loadQueue()
      if (error.code !== "stale-queue") controller._fail(error)
    })
  }

  function clearQueue() {
    controller._call("queueClear", {}, function() {
      queue.queueEntries = []
      queue._queueRevisionLoaded = Number(controller.snapshot.queueRevision ?? -1)
      queue.queueLength = 0
      controller.notify("Queue cleared")
    }, null)
  }
}
