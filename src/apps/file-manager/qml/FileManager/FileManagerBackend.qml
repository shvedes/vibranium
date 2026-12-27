pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import "../Vibranium/Common/Core/collections/BoundedCache.js" as BoundedCache

// The File Manager's native backend client (protocol 1). The backend
// (Dispatcher, lane threads and in-process thumbnail pool)
// runs in-process on a dedicated worker thread; this object keeps the same// request/event surface NativeBackend exposed without spawning a process.
QtObject {
  id: root

  readonly property var _backendBridge: typeof vbFileManagerBackend !== "undefined"
    ? vbFileManagerBackend : null

  readonly property int requiredProtocol: 1
  readonly property string buildHint: "The native File Manager backend is missing or incompatible. Run vb-update to install it."
  readonly property string stoppedMessage: "The File Manager backend stopped."

  property bool acceptingRequests: true
  readonly property bool ready: root._backendBridge ? root._backendBridge.ready : false
  readonly property bool starting: root._backendBridge ? root._backendBridge.starting : false
  readonly property bool stopping: root._backendBridge ? root._backendBridge.stopping : false
  readonly property bool failed: root._backendBridge ? root._backendBridge.failed : false
  readonly property string failure: root._backendBridge ? root._backendBridge.failure : ""
  readonly property string lastError: root._backendBridge ? root._backendBridge.lastError : ""
  readonly property bool available: root.ready || root.starting
  property string cancelReadCommand: "cancelRead"
  property string cancelOperationCommand: "cancel"

  signal event(var payload)
  property Connections bridgeEvents: Connections {
    target: root._backendBridge
    function onEvent(payload) { root.event(payload) }
  }

  function _syncBridge() {
    if (!root._backendBridge) return
    root._backendBridge.acceptingRequests = root.acceptingRequests
    root._backendBridge.cancelReadCommand = root.cancelReadCommand
    root._backendBridge.cancelOperationCommand = root.cancelOperationCommand
  }

  Component.onCompleted: root._syncBridge()
  onAcceptingRequestsChanged: root._syncBridge()
  onCancelReadCommandChanged: root._syncBridge()
  onCancelOperationCommandChanged: root._syncBridge()

  function start() {
    if (!root._backendBridge) return
    root._syncBridge()
    root._backendBridge.start()
  }

  function stop(shutdownCommand) {
    if (!root._backendBridge) return
    root._backendBridge.stop(shutdownCommand ?? "")
  }

  function request(command, args, onOk, onFail, onEvent, owner) {
    if (!root.acceptingRequests) return 0
    if (!root._backendBridge) return 0
    return root._backendBridge.request(command, args ?? {}, onOk, onFail, onEvent, owner)
  }

  function release(owner) {
    if (root._backendBridge) root._backendBridge.release(owner)
  }

  function scheduleMemoryReclaim() {
    memoryReclaimTimer.restart()
  }

  property Timer memoryReclaimTimer: Timer {
    id: memoryReclaimTimer
    // Let large model replacements finish publishing before collecting
    // their retired rows. A navigation burst needs just one collection.
    interval: 800
    onTriggered: root._backendBridge?.reclaimMemory()
  }

  function withdraw(id) {
    return root._backendBridge ? root._backendBridge.withdraw(id) : false
  }

  property int thumbnailRevision: 0
  // The last printer snapshot survives a window close. The backend process
  // stops with the app, so this is a shell-session cache, not persisted state;
  // it lets the next File Manager window build its menu immediately while a
  // fresh Print-lane read runs in the background.
  property var printStatus: null
  property double printStatusAt: 0
  property bool printStatusLoading: false
  property var stagedOutputs: ({})
  // Discovery belongs to the session, not to the transient window: start it
  // as soon as the app opens, on the Print lane, and keep one request in
  // flight. No caller waits for it.
  function refreshPrintStatus(force) {
    if (root.printStatusLoading || !root.acceptingRequests) return
    // A live menu or dialog may ask again immediately; keep the snapshot warm
    // without starting one CUPS read per pointer move. A forced read is used
    // at startup and after backend readiness.
    if (force !== true && root.printStatus !== null
        && Date.now() - root.printStatusAt < 5000) return
    root.printStatusLoading = true
    const generation = ++root._printStatusGeneration
    const finish = result => {
      // A late reply from a killed or timed-out backend must not overwrite a
      // newer snapshot or clear a newer loading latch.
      if (generation !== root._printStatusGeneration) return
      root._printStatusDeadline.stop()
      root.printStatusLoading = false
      if (result !== undefined) {
        root.printStatus = result
        root.printStatusAt = Date.now()
      } else {
        // Keep any previous snapshot visible, but make the next menu open
        // retry instead of treating the failed read as fresh.
        root.printStatusAt = 0
      }
    }
    const id = root.request("printStatus", {}, result => finish(result), () => finish())
    // Admission refused the read; the latch must not stay on a request that
    // was never written.
    if (id === 0) root.printStatusLoading = false
    else root._printStatusDeadline.restart()
  }
  property int _printStatusGeneration: 0
  // CUPS calls the backend bounds at four seconds. The window waits slightly
  // longer so a healthy reply wins, then clears the latch on its own: a
  // backend that died without a terminal reply must not wedge the menu.
  property var _printStatusDeadline: Timer {
    interval: 5000
    onTriggered: {
      if (!root.printStatusLoading) return
      root._printStatusGeneration += 1
      root.printStatusLoading = false
    }
  }
  property var _stagedByRequest: new Map()
  signal stagedOutputsPublished(var outputs)
  property var archiveCapabilities: null
  property var _operations: []
  property var _operationNotices: ({})
  property var _operationCapabilities: null
  property bool _batchCancel: false
  // Windows close independently: a confirmed stop-and-close marks only its
  // owning window's operations, so another window keeps working. The
  // journal stays one backend registry; ownership is a tag on each task.
  property var _closingOwners: ({})
  readonly property bool closingAfterOperations: Object.keys(root._closingOwners).length > 0
  readonly property int operationCount: root._operations.length
  readonly property bool busy: root.operationCount > 0
  readonly property bool canCancel: root._operations.some(task => root.canCancelOperation(task))
  // An operation with no owner tag (a direct backend caller outside a
  // window) counts for every window: close protection must never lose
  // work just because attribution is missing. Window-initiated work
  // always carries its owner's key, so in production the fallback only
  // ever fires for legacy internal callers.
  function _taskOwnedBy(task, owner) {
    return !owner || !task.owner || task.owner === owner
  }
  function busyFor(owner) {
    return owner ? root._operations.some(task => root._taskOwnedBy(task, owner))
      : root.busy
  }
  function canCancelFor(owner) {
    return owner ? root._operations.some(task =>
        root._taskOwnedBy(task, owner) && root.canCancelOperation(task)) : root.canCancel
  }
  function closingFor(owner) {
    return owner ? root._closingOwners[owner] === true : root.closingAfterOperations
  }
  function beginCloseAfterOperations(owner) {
    if (!owner) return
    const next = Object.assign({}, root._closingOwners)
    next[owner] = true
    root._closingOwners = next
  }
  function endCloseAfterOperations(owner) {
    if (!owner || root._closingOwners[owner] !== true) return
    const next = Object.assign({}, root._closingOwners)
    delete next[owner]
    root._closingOwners = next
  }
  function closingWindowIds() {
    return Object.keys(root._closingOwners)
  }
  readonly property var fileTask: root._taskFor("files")
  readonly property var archiveTask: root._taskFor("archive")
  readonly property bool archiveBusy: root.archiveTask?.running === true
  property var _archiveConflictArgs: null
  signal archivePasswordRequested()
  signal archiveConflictRequested()

  // The notice pile's inputs. A card is created for every task that has a
  // slot to report on, follows its content in place, and settles into the same
  // card when the task ends. Signals rather than array reads because the
  // backend replaces task objects instead of mutating them (a card bound to
  // one would freeze on its first frame), and because a task that ends without
  // a notice must still take its card down.
  signal taskStarted(var task)
  signal taskUpdated(var task)
  signal taskFinished(var task)
  signal noticeSettled(var notice, string slot)
  signal noticeCleared(string slot, string owner)

  property int _operationSeq: 0
  property int _thumbnailWorkers: 1
  property var _thumbnailJobs: new Map()
  property int _thumbnailActive: 0
  // Paths let recycled delegates recover their last thumbnail without
  // keeping decoded images or GPU textures for an entire directory.
  property var _recentThumbnails: BoundedCache.create(512)

  onEvent: payload => {
    if (payload.event === "stagedOutputs" && root.ready) {
      const byDirectory = Object.assign({}, root.stagedOutputs)
      const entries = payload.entries.filter(entry => root._stagedByRequest.has(entry.requestId))
      if (entries.length > 0) byDirectory[payload.path] = entries
      else delete byDirectory[payload.path]
      root.stagedOutputs = byDirectory
      for (const entry of entries) {
        const tracked = root._stagedByRequest.get(entry.requestId)
        const slash = payload.path.endsWith("/") ? "" : "/"
        tracked?.set(payload.path + slash + entry.name, entry)
      }
    }
    if (payload.event === "progress" && root._operationCapabilities === null) {
      // Protocol 1 backends without operation metadata broadcast file progress.
      const task = root.fileTask
      if (task?.running)
        root._updateOperation(task.key, { progress: payload })
    }
    if (payload.event !== "ready") return
    root._operationCapabilities = payload.operations ?? null
    root._batchCancel = payload.batchCancel === true
    root.request("archiveCapabilities", {}, result => { root.archiveCapabilities = result },
      () => { root.archiveCapabilities = null })
    const workers = Number(payload.thumbnailWorkers ?? 3)
    root._thumbnailWorkers = Number.isInteger(workers) && workers > 0 ? workers : 1
    Qt.callLater(root._pumpThumbnails)
    // Retry the startup print snapshot if the pre-handshake request was
    // refused or failed. This is a no-op while one is still in flight.
    root.refreshPrintStatus(true)
  }

  onReadyChanged: if (!root.ready) root.stagedOutputs = ({})

  function startSession() {
    root.acceptingRequests = true
    root.start()
  }

  function endSession() {
    root.acceptingRequests = false
    root.printStatusLoading = false
    root._printStatusDeadline.stop()
    root._closingOwners = ({})
    root._operationNotices = ({})
    root._archiveConflictArgs = null
    root.archiveCapabilities = null
    root.stagedOutputs = ({})
    root._stagedByRequest.clear()
    for (const job of root._thumbnailJobs.values()) job.listeners.clear()
    root._thumbnailJobs.clear()
    root.stop("shutdown")
  }

  function _taskFor(slot) {
    return root._operations.find(task => task.slot === slot) ?? root._operationNotices[slot] ?? null
  }

  function _addOperation(command, notice) {
    const key = {}
    // A scalar token as well as the object key: the pile matches updates to
    // their card on it, and object identity does not survive being marshalled
    // through a signal argument. The token is copied with the task, so every
    // later update of this operation carries it.
    const token = "op" + root._operationSeq++
    // An operation starts silent. The backend's first eligible progress
    // event (or a terminal reply that says the run was substantial) promotes
    // it, and only then does the window create a card.
    const task = Object.assign(
      { key: key, token: token, command: command, running: true, notified: false },
      notice ?? {})
    root._operations = root._operations.concat([task])
    return key
  }

  function _updateOperation(key, changes) {
    const index = root._operations.findIndex(task => task.key === key)
    if (index < 0) return
    const previous = root._operations[index]
    const next = root._operations.slice()
    const merged = Object.assign({}, previous, changes)
    // The backend marks an event eligible with `notice`. Deriving the latch
    // here, rather than at each producer, keeps direct probes and future
    // callers on the same rule as the request stream.
    if (merged.progress?.notice === true) merged.notified = true
    next[index] = merged
    root._operations = next
    root.taskUpdated(next[index])
    if (next[index].notified === true && previous.notified !== true
        && next[index].slot) {
      root.taskStarted(next[index])
    }
  }

  function _finishOperation(key, result) {
    const task = root._operations.find(item => item.key === key)
    if (!task) return
    // Prompts own the continuation even when the operation finished too
    // quickly for a progress card.
    const report = task.notified === true || result?.failed === true
      || result?.cancelled === true || result?.conflict || result?.retry
    if (task.slot && result && report) {
      const notice = Object.assign({}, task,
        { running: false, cancelling: false, phase: "" }, result)
      root._operationNotices = Object.assign({}, root._operationNotices, {
        [task.slot]: notice
      })
      root.noticeSettled(notice, String(task.slot))
    } else if (task.slot) {
      // Finished with nothing to report: the card comes down without a dwell.
      root.taskFinished(task)
    }
    root._operations = root._operations.filter(item => item.key !== key)
  }

  function dismissOperationNotice(slot, owner) {
    if (root._operations.some(task => task.slot === slot)) return
    const current = root._operationNotices[slot]
    // Notices are per-window presentation: one window dismissing its
    // settled card must not clear another window's.
    if (owner && current?.owner && current.owner !== owner) return
    root._operationNotices = Object.assign({}, root._operationNotices, { [slot]: null })
    root.noticeCleared(String(slot), String(owner ?? ""))
  }

  // Register before writing the request. The terminal reply follows all
  // backend cleanup, and a callback can register follow-up work in the same turn.
  // `owner` is the requesting window's key: it tags the task so close
  // protection and cancellation stay scoped to that window while the
  // backend process itself is shared.
  function mutate(command, args, onOk, onFail, notice, onSettled, owner) {
    const stamped = owner ? Object.assign({}, notice, { owner: owner }) : notice
    if (!root.acceptingRequests || root.closingFor(owner)) return 0
    notice = stamped
    const key = root._addOperation(command, notice)
    // A rejected admission invokes onFail synchronously.
    let id = 0
    function settle(callback, value, succeeded) {
      const staged = root._stagedByRequest.get(id)
      root._stagedByRequest.delete(id)
      if (succeeded && staged?.size && Array.isArray(value.targets) && root.acceptingRequests) {
        const targets = new Set(value.targets)
        const published = []
        for (const [path, entry] of staged)
          if (targets.has(entry.outputPath)) published.push({ path: path, entry: entry })
        if (published.length > 0) root.stagedOutputsPublished(published)
      }
      if (staged?.size) {
        const byDirectory = Object.assign({}, root.stagedOutputs)
        for (const path of Object.keys(byDirectory)) {
          const entries = byDirectory[path].filter(entry => entry.requestId !== id)
          if (entries.length > 0) byDirectory[path] = entries
          else delete byDirectory[path]
        }
        root.stagedOutputs = byDirectory
      }
      if (value?.notice === true) root._updateOperation(key, { notified: true })
      let outcome = null
      try {
        if (typeof callback === "function" && root.acceptingRequests)
          outcome = callback(value) ?? null
      } finally {
        root._finishOperation(key, outcome)
      }
      if (typeof onSettled === "function" && root.acceptingRequests) onSettled(outcome)
    }
    id = root.request(command, args, result => settle(onOk, result, true),
      error => settle(onFail, error, false), event => {
        if (event.event === "progress")
          root._updateOperation(key, { progress: event, phase: event.phase ?? "running" })
      })
    if (id === 0) {
      // Admission refused the request; the caller's failure path already ran
      // through settle. Remove the registry entry instead of leaving a card
      // that can never finish.
      root._stagedByRequest.delete(0)
      root._operations = root._operations.filter(item => item.key !== key)
      return 0
    }
    root._stagedByRequest.set(id, new Map())
    root._updateOperation(key, { id: id })
    return id
  }

  function canCancelOperation(task) {
    return task?.running === true &&
      (root._operationCapabilities?.[task.command] ?? task.cancellable) === true
  }

  function cancelOperation(task) {
    root._cancelTasks([task])
  }

  function cancelOperations() {
    root._cancelTasks(root._operations)
  }

  function cancelOperationsFor(owner) {
    root._cancelTasks(owner ? root._operations.filter(task => root._taskOwnedBy(task, owner))
      : root._operations)
  }

  // The slot tasks one window may draw. Slots stay global in the backend
  // (one Files lane, one Archives lane), but a card belongs to the window
  // whose operation it reports; unowned tasks fall back to every window,
  // matching busyFor above.
  function fileTaskFor(owner) {
    return owner ? (root._operations.find(task => task.slot === "files" && root._taskOwnedBy(task, owner))
      ?? (root._taskOwnedBy(root._operationNotices["files"] ?? {}, owner)
        && root._operationNotices["files"] ? root._operationNotices["files"] : null))
      : root._taskFor("files")
  }
  function archiveTaskFor(owner) {
    return owner ? (root._operations.find(task => task.slot === "archive" && root._taskOwnedBy(task, owner))
      ?? (root._taskOwnedBy(root._operationNotices["archive"] ?? {}, owner)
        && root._operationNotices["archive"] ? root._operationNotices["archive"] : null))
      : root._taskFor("archive")
  }

  // A caller may hold a copy of a task rather than the live entry: the pile
  // seeds its cards from property reads, and those marshal the object. Resolve
  // back to the queued task by its token before touching it, so a cancel still
  // reaches the operation the card is drawn from.
  function _liveOperation(task) {
    if (!task) return null
    for (const item of root._operations) {
      if (task.token !== undefined && item.token === task.token) return item
      if (task.token === undefined && task.id !== undefined && item.id === task.id) return item
      if (task.token === undefined && task.id === undefined && item.key === task.key) return item
    }
    return null
  }

  function _cancelTasks(tasks) {
    const sent = []
    for (const incoming of tasks) {
      const task = root._liveOperation(incoming)
      if (!task) continue
      if (!root.canCancelOperation(task) || task.cancelling || !task.id) continue
      root._updateOperation(task.key, { cancelling: true })
      if (!root.withdraw(task.id)) sent.push(task)
    }
    if (sent.length === 0) return
    const reset = task => root._updateOperation(task.key, { cancelling: false })
    if (sent.length === 1 || !root._batchCancel) {
      for (const task of sent) {
        root.request("cancel", { target: task.id }, result => {
          if (result.cancelled !== true) reset(task)
        }, () => reset(task))
      }
      return
    }
    root.request("cancel", { targets: sent.map(task => task.id) }, result => {
      const cancelled = new Set(result.cancelledTargets ?? [])
      for (const task of sent) {
        if (!cancelled.has(task.id)) reset(task)
      }
    }, () => sent.forEach(reset))
  }

  function closeLabel() {
    const task = root._operations[0]
    return root._operations.length === 1 ? String(task.label ?? "A file operation")
      : root._operations.length + " operations"
  }

  function closeLabelFor(owner) {
    const mine = owner ? root._operations.filter(task => root._taskOwnedBy(task, owner))
      : root._operations
    if (mine.length === 0) return "A file operation"
    return mine.length === 1 ? String(mine[0].label ?? "A file operation")
      : mine.length + " operations"
  }

  function startArchive(spec, args, owner) {
    if (root.archiveBusy || root.closingFor(owner)) return false
    root.discardArchiveConflict()
    return root._submitArchive(spec, spec.command, Object.assign({}, args, { resolveConflicts: true }),
      String(args.destination), owner) !== 0
  }

  function _submitArchive(spec, command, args, destination, owner) {
    const compressing = spec.command === "archiveCompress"
    const format = compressing
      ? (root.archiveCapabilities?.formats ?? []).find(option => option.id === args.format)
      : null
    const presentation = {
      slot: "archive", kind: spec.command, cancellable: true,
      trashSource: spec?.trashSource === true || args?.trashSource === true,
      label: compressing ? "Compressing…" : "Extracting…",
      // The settled label replaces this one; while the job runs the card names
      // the file it is writing.
      archiveName: compressing && command === "archiveCompress"
        ? String(args.name ?? "") + String(format?.suffix ?? "") : "",
      phase: compressing ? "preparing" : "running",
      unknownCounts: !compressing,
      owner: owner ?? spec.owner ?? ""
    }
    return root.mutate(command, args, result => {
      if (result.conflict?.entries?.length > 0) {
        root._archiveConflictArgs = compressing ? args : null
        return { label: String(result.conflict.entries[0].name) + " already exists",
          conflict: result.conflict }
      }
      const trashed = spec?.trashSource === true || args?.trashSource === true
      return { label: compressing ? "Archive created"
        : trashed ? "Archive extracted and moved to Trash" : "Archive extracted",
        summary: result.summary }
    }, error => {
      if (command === "archiveResolve") root.request("archiveDiscard", { token: args.token })
      if (!compressing && (error.code === "password-required" || error.code === "wrong-password")) {
        return {
          label: error.code === "wrong-password" ? "Incorrect archive password" : "Archive password required",
          retry: Object.assign({}, spec, { destination: destination, needsPassword: true }),
          retryMessage: error.code === "wrong-password" ? String(error.message ?? "") : ""
        }
      }
      const cancelled = error.code === "cancelled"
      const verb = compressing ? "Compression" : "Extraction"
      return { label: cancelled ? verb + " cancelled" : String(error.message ?? (verb + " failed")),
        cancelled: cancelled, failed: !cancelled }
    }, presentation, outcome => {
      if (outcome?.conflict && !root.closingFor(owner)) root.archiveConflictRequested()
      else if (outcome?.retry && !root.closingFor(owner)) root.archivePasswordRequested()
    }, owner)
  }

  function resolveArchiveConflict(overwrite, name) {
    const task = root.archiveTask
    const conflict = task?.conflict
    if (!conflict) return
    root.dismissOperationNotice("archive", task.owner)
    const spec = { command: task.kind, trashSource: task.trashSource === true }
    if (conflict.token) {
      root._submitArchive(spec, "archiveResolve", {
        token: conflict.token, overwrite: overwrite, name: name
      }, conflict.destination, task.owner)
    } else {
      const first = conflict.entries[0]
      const args = Object.assign({}, root._archiveConflictArgs, {
        name: overwrite ? first.name : name,
        keepBoth: !overwrite,
        overwriteVersion: overwrite ? first.version : ""
      })
      root._archiveConflictArgs = null
      root._submitArchive(spec, task.kind, args, conflict.destination, task.owner)
    }
  }

  function discardArchiveConflict() {
    const conflict = root.archiveTask?.conflict
    if (!conflict) return
    if (conflict.token) root.request("archiveDiscard", { token: conflict.token })
    root._archiveConflictArgs = null
    root.dismissOperationNotice("archive", root.archiveTask?.owner)
  }

  function subscribeThumbnail(key, args, priority, callback) {
    let job = root._thumbnailJobs.get(key)
    if (job === undefined) {
      // The backend uses replaceKey for latest-wins reads. Reusing the viewport
      // key here means cancelling a decode is the same control request as
      // cancelling an obsolete listing.
      job = { key: key, args: Object.assign({}, args, { replaceKey: key }),
        listeners: new Map(), priority: 0, started: false }
      root._thumbnailJobs.set(key, job)
    }
    job.listeners.set(callback, priority)
    job.priority = Math.max(job.priority, priority)
    Qt.callLater(root._pumpThumbnails)
    return job
  }

  function unsubscribeThumbnail(job, callback) {
    if (job === null || root._thumbnailJobs.get(job.key) !== job) return
    job.listeners.delete(callback)
    if (job.listeners.size === 0) {
      root._thumbnailJobs.delete(job.key)
      // A queued job is simply forgotten. A running one is cancelled by key:
      // the decoder returns at its next bounded wait and the worker slot is
      // released without waiting for the full decode deadline.
      if (job.started && !root.withdraw(job.id) && root.ready && root.cancelReadCommand !== "")
        root.request(root.cancelReadCommand, { replaceKey: job.key })
      return
    }
    if (!job.started) root._updateThumbnailPriority(job)
  }

  function prioritizeThumbnail(job, callback, priority) {
    if (job === null || job.started || !job.listeners.has(callback)) return
    job.listeners.set(callback, priority)
    root._updateThumbnailPriority(job)
    Qt.callLater(root._pumpThumbnails)
  }

  function _updateThumbnailPriority(job) {
    job.priority = 0
    for (const priority of job.listeners.values()) job.priority = Math.max(job.priority, priority)
  }

  function invalidateThumbnails() {
    BoundedCache.clear(root._recentThumbnails)
    root.thumbnailRevision += 1
  }

  function recentThumbnail(identity) {
    return BoundedCache.get(root._recentThumbnails, identity) ?? ""
  }

  function rememberThumbnail(identity, path) {
    BoundedCache.put(root._recentThumbnails, identity, path)
  }

  function _pumpThumbnails() {
    if (!root.acceptingRequests || root.stopping) return
    // Keep requests in the viewport until a decoder has room. Recycled
    // delegates can withdraw queued work without touching the backend.
    while (root._thumbnailActive < root._thumbnailWorkers) {
      let next = null
      for (const job of root._thumbnailJobs.values()) {
        if (job.started || job.listeners.size === 0) continue
        if (next === null || job.priority > next.priority) next = job
        if (job.priority === 2) break
      }
      if (next === null) break
      root._startThumbnail(next)
    }
  }

  function _startThumbnail(job) {
    job.started = true
    root._thumbnailActive += 1
    function done(path, retry) {
      root._thumbnailActive -= 1
      // Recycled delegates may already have subscribed to the same key.
      if (root._thumbnailJobs.get(job.key) === job) root._thumbnailJobs.delete(job.key)
      for (const callback of job.listeners.keys()) callback(path, retry)
      job.listeners.clear()
      Qt.callLater(root._pumpThumbnails)
    }
    job.id = root.request("thumbnail", job.args,
      result => done(String(result.path ?? ""), result.retry === true),
      error => done("", error.code === "busy" || error.code === "backend-unavailable"))
  }
}
