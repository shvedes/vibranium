pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Core 1.0
import Vibranium.Host 1.0
import Vibranium.Common.Io 1.0

// The picker's own vb-app-file-manager session. It is the same executable and
// protocol the File Manager window uses, in a separate process: opening or
// closing either application can neither stop the other's backend nor
// disturb its requests, and the picker works while the File Manager window
// is closed. Commands are read-only plus mkdir, trash, delete,
// mount/unmount/unlock (the window sends those); nothing here exposes the
// File Manager's root/admin mode, and admin:// paths are never sent — picker
// safety there rests on this QML never asking. Permanent delete is confirmed
// in the window; Move to Trash is immediate like the File Manager.
//
// The process is started by FilePickerWindow when a visit begins and stopped
// when the visit settles, so an idle shell keeps no filesystem workers.
NativeBackend {
  id: root

  property string pinnedBackendPath: ""
  readonly property string configuredPath: {
    const picker = String(VbHost.env("VIBRANIUM_PICKER_BACKEND") ?? "")
    if (picker !== "") return picker
    return String(VbHost.env("VIBRANIUM_FILE_MANAGER_BACKEND") ?? "")
  }
  // A shell started outside the UWSM environment has no native root exported.
  // Prefer an existing candidate (generation, packaged/checkout executable
  // root, then the legacy generation path) so the backend stays startable
  // without spawning an empty command.
  readonly property string nativeRoot: {
    return String(VbHost.env("VIBRANIUM_NATIVE_ROOT") ?? "").replace(/\/+$/, "")
  }
  readonly property string backendPath: {
    if (root.pinnedBackendPath !== "") return root.pinnedBackendPath
    if (root.configuredPath !== "") return root.configuredPath
    const home = String(VbHost.env("HOME") ?? "").replace(/\/+$/, "")
    const candidates = [
      root.nativeRoot !== "" ? root.nativeRoot + "/current/bin/vb-app-file-manager" : "",
      VbPaths.binRoot !== "" ? VbPaths.binRoot + "/vb-app-file-manager" : "",
      home !== "" ? home + "/.local/lib/vibranium/current/bin/vb-app-file-manager" : ""
    ]
    for (const candidate of candidates) {
      if (candidate !== "" && VbHost.statPath(candidate).exists) return candidate
    }
    for (const candidate of candidates) {
      if (candidate !== "") return candidate
    }
    return ""
  }

  // One presentation owns one helper process group. The portal pins the
  // helper to its own generation; direct probes keep the env fallback.
  processGroup: true

  // --vb-backend selects the backend entry linked into the single
  // vb-app-file-manager binary, without starting the GUI session.
  command: [root.backendPath, "--vb-backend"]
  serviceName: "filePicker"
  requiredProtocol: 1
  buildHint: "The native file backend is missing or incompatible. Run vb-update to install it."
  stoppedMessage: "The file backend stopped."
  cancelReadCommand: "cancelRead"
  cancelOperationCommand: ""

  property int thumbnailRevision: 0
  property int _thumbnailWorkers: 1
  property var _thumbnailJobs: new Map()
  property int _thumbnailActive: 0
  // Paths let recycled delegates recover their last thumbnail without
  // keeping decoded images or GPU textures for an entire directory.
  property var _recentThumbnails: BoundedCache.create(512)

  onEvent: payload => {
    if (payload.event !== "ready") return
    const workers = Number(payload.thumbnailWorkers ?? 3)
    root._thumbnailWorkers = Number.isInteger(workers) && workers > 0 ? workers : 1
    Qt.callLater(root._pumpThumbnails)
  }

  function startSession() {
    teardownTimer.stop()
    // A new presentation must not wait on a helper from the previous one.
    if (root.stopping && root.processRunning) root.killProcessGroup()
    root.acceptingRequests = true
    root.start()
  }

  function endSession() {
    root.acceptingRequests = false
    for (const job of root._thumbnailJobs.values()) job.listeners.clear()
    root._thumbnailJobs.clear()
    root.stop("shutdown")
    if (root.processRunning) teardownTimer.restart()
  }

  property Timer _teardownTimer: Timer {
    id: teardownTimer
    interval: 2000
    repeat: false
    onTriggered: root.killProcessGroup()
  }

  // Thumbnail subscriptions: the same discipline as the File Manager's
  // backend (one job per content key, viewport priorities, latest-wins
  // cancellation by replaceKey), scoped to this picker-only session.
  function subscribeThumbnail(key, args, priority, callback) {
    let job = root._thumbnailJobs.get(key)
    if (job === undefined) {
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
    if (job === null || job === undefined || root._thumbnailJobs.get(job.key) !== job) return
    job.listeners.delete(callback)
    if (job.listeners.size === 0) {
      root._thumbnailJobs.delete(job.key)
      if (job.started && !root.withdraw(job.id) && root.ready && root.cancelReadCommand !== "")
        root.request(root.cancelReadCommand, { replaceKey: job.key })
      return
    }
    if (!job.started) root._updateThumbnailPriority(job)
  }

  function prioritizeThumbnail(job, callback, priority) {
    if (job === null || job === undefined || job.started || !job.listeners.has(callback)) return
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
