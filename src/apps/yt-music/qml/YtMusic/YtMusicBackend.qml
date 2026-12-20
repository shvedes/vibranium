pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Common.Ui 1.0
import Vibranium.Host 1.0

// YT Music's native backend client (protocol 1): an in-process bridge
// to the Service hosted by the standalone app. The facade owns the one
// instance; this object keeps the same JSON request/event handling and
// typed signals as the former socket client, without launching or
// connecting to a separate daemon. Closing the app process ends
// playback.
QtObject {
  id: root

  readonly property string bridgePath: ""
  readonly property string backendPath: ""
  readonly property string socketPath: ""

  property string serviceName: "ytMusic"
  property string buildHint: "The native YT Music backend is missing or incompatible. Run vb-update to install it."

  property bool ready: false
  property bool starting: false
  property bool stopping: false
  property bool acceptingRequests: true
  property bool failed: false
  property string failure: ""
  property string lastError: ""
  readonly property bool available: root.ready || root.starting

  property double _nextId: 1
  property var _pending: ({})
  property var _queue: []
  property bool _wantConnect: false
  property bool _restartRequested: false
  readonly property int _queueLimit: 128

  readonly property var _backendBridge: typeof vbYtMusicBackend !== "undefined"
    ? vbYtMusicBackend : null

  // Raw backend events (untagged lines), kept for parity with the
  // shared transport shape; typed signals below carry the kinds this
  // client understands.
  signal event(var payload)
  signal snapshotChanged(var snapshot)
  signal artworkReady(string url, int size, string path)
  signal downloadsChanged(var payload)
  signal lyricsChanged(var payload)
  signal libraryChanged(var payload)
  signal libraryPlaylistsChanged(var payload)
  signal artistTrackCount(var payload)
  // The service announced a deliberate quit (tray / MPRIS). The facade
  // stops wanting work and the app closes its window.
  signal quitAnnounced()

  property Connections _bridgeConnections: Connections {
    target: root._backendBridge
    ignoreUnknownSignals: true
    function onMessage(message) {
      root._dispatchMessage(message)
    }
  }

  function call(command, args, onOk, onFail) {
    return root._request(command, args, onOk, onFail, undefined)
  }

  function request(command, args, onOk, onFail) {
    return root._request(command, args, onOk, onFail, undefined)
  }

  function reclaimMemory() {
    root._backendBridge?.reclaimMemory()
  }

  function requestOwned(command, args, onOk, onFail, owner) {
    return root._request(command, args, onOk, onFail, owner)
  }

  // Drop still-pending work owned by `owner` without settling it (the
  // replacement request supersedes it). The controller does not use
  // this; generation fencing there covers its browse work.
  function release(owner) {
    if (owner === undefined || owner === null) return
    for (const key of Object.keys(root._pending)) {
      if (root._pending[key].owner === owner) delete root._pending[key]
    }
    root._queue = root._queue.filter(queued => root._pending[String(queued.id)] !== undefined)
  }

  function _request(command, args, onOk, onFail, owner) {
    if (!root.acceptingRequests || root.stopping) {
      if (typeof onFail === "function")
        onFail({ code: "backend-stopping", message: "The YT Music backend is closing." })
      return 0
    }
    if (!root.ready && root._queue.length >= root._queueLimit) {
      if (typeof onFail === "function")
        onFail({ code: "busy", message: "The native request queue is full" })
      return 0
    }
    const id = root._nextId++
    const message = Object.assign({}, args ?? ({}), { id: id, cmd: command, interactive: true })
    const line = JSON.stringify(message) + "\n"
    root._pending[String(id)] = { onOk: onOk, onFail: onFail, owner: owner }
    if (root.ready) {
      root._writeLine(line)
      return id
    }
    root._queue.push({ id: id, line: line })
    if (!root.starting) root.ensureStarted()
    return root._pending[String(id)] !== undefined ? id : 0
  }

  // Start (or restart after an explicit quit) the backend. The facade
  // calls this on presentation, never the read-only status projection;
  // requests issued while it starts queue here and flush in order on
  // the handshake.
  function ensureStarted() {
    root.acceptingRequests = true
    if (root.stopping) {
      root._restartRequested = true
      return
    }
    if (root.ready) {
      root._wantConnect = true
      return
    }
    if (root._wantConnect && root.starting)
      return
    root.failed = false
    root.failure = ""
    root.lastError = ""
    root._restartRequested = false
    root._wantConnect = true
    root.starting = true
    if (root._backendBridge === null || typeof root._backendBridge.start !== "function") {
      root._failStart(root.buildHint, "backend-unavailable")
      return
    }
    root._backendBridge.start()
  }

  // Parity with the shared transport's start: presentation entry
  // points (the facade) use ensureStarted, which resets the
  // accepting gate itself.
  function start() {
    root.ensureStarted()
  }

  // Explicit quit (Settings): ask the service to shut down, then stop
  // accepting work until ensureStarted runs again.
  function shutdownBackend() {
    if (root.stopping) return
    root.acceptingRequests = false
    root._restartRequested = false
    root._wantConnect = false
    root.stopping = true
    const canSend = root._backendBridge !== null
      && typeof root._backendBridge.request === "function"
    if (canSend) {
      const id = root._nextId++
      root._writeLine(JSON.stringify({ id: id, cmd: "shutdown" }) + "\n")
    }
    root.ready = false
    root.starting = false
    root.failed = false
    root.failure = ""
    root._failAll("backend-stopping", "The YT Music backend is closing.")
    root._finishDisconnect()
  }

  // Parity with the shared transport's stop: an argument asks the
  // service to shut down; without one this is a plain disconnect.
  function stop(shutdownCommand) {
    if (shutdownCommand) root.shutdownBackend()
    else root.disconnectOnly()
  }

  // Process exit/facade teardown: drop the client state without asking
  // the service to stop separately (the app process owns its lifetime).
  function disconnectOnly() {
    root._wantConnect = false
    root._restartRequested = false
    root.ready = false
    root.starting = false
    root.stopping = false
    // Teardown drops pending callbacks: their owners may already be gone.
    root._pending = ({})
    root._queue = []
  }

  function clientAttached() {
    if (!root.acceptingRequests || (!root.ready && !root.starting)) return
    root._wantConnect = true
    root.call("clientAttached", {})
  }

  function clientDetached() {
    if (!root.acceptingRequests) return
    if (!root.ready) {
      if (root.starting) root.disconnectOnly()
      return
    }
    root._wantConnect = false
    root.call("clientDetached", {})
  }

  function _finishDisconnect() {
    root.stopping = false
    if (root._restartRequested) {
      root._restartRequested = false
      root.ensureStarted()
    }
  }

  function _failStart(message, code) {
    root._wantConnect = false
    root.ready = false
    root.starting = false
    root.failed = true
    root.failure = message
    root.lastError = message
    root._failAll(code, message)
  }

  function _writeLine(line) {
    if (root._backendBridge === null || typeof root._backendBridge.request !== "function")
      return
    let message = null
    try {
      message = JSON.parse(String(line ?? "").trim())
    } catch (_error) {
      return
    }
    if (message !== null && typeof message === "object")
      root._backendBridge.request(message)
  }

  function _flushQueue() {
    const queued = root._queue
    root._queue = []
    for (let i = 0; i < queued.length; i++) {
      const entry = queued[i]
      if (root._pending[String(entry.id)] === undefined) continue
      root._writeLine(entry.line)
    }
  }

  function _failAll(code, message) {
    const pending = root._pending
    root._pending = ({})
    root._queue = []
    for (const entry of Object.values(pending)) {
      if (typeof entry.onFail === "function")
        entry.onFail({ code: code, message: message })
    }
  }

  function _routeEvent(message) {
    root.event(message)
    if (message.event === "changed")
      root.snapshotChanged(message.snapshot ?? ({}))
    else if (message.event === "artworkReady")
      root.artworkReady(String(message.url ?? message.key ?? ""),
        Math.round(Number(message.size ?? 0) || 0),
        String(message.path ?? ""))
    else if (message.event === "downloadsChanged")
      root.downloadsChanged(message)
    else if (message.event === "lyricsChanged")
      root.lyricsChanged(message)
    else if (message.event === "libraryChanged")
      root.libraryChanged(message)
    else if (message.event === "libraryPlaylists")
      root.libraryPlaylistsChanged(message)
    else if (message.event === "artistTrackCount")
      root.artistTrackCount(message)
    else if (message.event === "quitting") {
      root.acceptingRequests = false
      root._wantConnect = false
      root._restartRequested = false
      root.ready = false
      root.starting = false
      root._failAll("backend-stopping", "The YT Music backend is closing.")
      root.quitAnnounced()
    }
    // browseUpdated has no typed signal here: it rides the generic
    // event above for consumers that subscribe to raw lines.
  }

  function _onReady(message) {
    const protocol = Number(message.protocol ?? 0)
    if (protocol !== 1) {
      root._failStart(root.buildHint + " (protocol mismatch: backend protocol "
                      + protocol + ", expected 1)", "protocol-mismatch")
      return
    }
    // Flush before flipping ready so ready-change handlers (which run
    // synchronously) queue behind work admitted earlier.
    root._flushQueue()
    root.ready = true
    root.starting = false
    root.failed = false
    root.failure = ""
    root.lastError = ""
    if (message.snapshot !== undefined)
      root.snapshotChanged(message.snapshot ?? ({}))
    root.event(message)
  }

  function _dispatchMessage(message) {
    if (root.stopping) return
    if (message === null || typeof message !== "object") return

    if (message.event === "ready") {
      root._onReady(message)
      return
    }
    if (message.event === "error" && message.id === undefined) {
      root.lastError = String(message.message ?? "")
      if (root.lastError !== "") Log.warn(root.serviceName, root.lastError)
      root.event(message)
      return
    }
    if (message.id !== undefined) {
      const key = String(message.id)
      const entry = root._pending[key]
      if (entry === undefined) {
        if (typeof message.event === "string") root._routeEvent(message)
        return
      }
      delete root._pending[key]
      if (message.ok === true) {
        if (typeof entry.onOk === "function") entry.onOk(message.result ?? {})
        return
      }
      const error = message.error && typeof message.error === "object"
        ? message.error
        : { code: "failed", message: "The YT Music backend request failed" }
      if (typeof entry.onFail === "function") entry.onFail(error)
      return
    }
    if (typeof message.event === "string") root._routeEvent(message)
  }

  function _onLine(line) {
    if (root.stopping) return
    const text = String(line ?? "")
    if (text.length === 0) return
    let message = null
    try {
      message = JSON.parse(text)
    } catch (_error) {
      Log.warn(root.serviceName, "unreadable backend line: " + text.slice(0, 160))
      return
    }
    root._dispatchMessage(message)
  }
}
