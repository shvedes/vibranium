pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import Quickshell.Io
import qs.common

// YT Music's native backend client (protocol 1): an independent socket
// service client, not a child process. The facade owns the one
// instance (playback must outlive the window and the shell); this
// object connects to the daemon's unix socket, launching it detached
// with `--daemonize` when no handshake arrives. It only translates
// between the socket's JSON lines and typed signals; it never decides
// when the service starts for presentation, and disconnecting the
// socket (shell exit) never asks the service to stop — only
// shutdownBackend() sends the explicit `shutdown` command.
QtObject {
  id: root

  readonly property string configuredPath: String(
    Quickshell.env("VIBRANIUM_YT_MUSIC_BACKEND") ?? "")
  readonly property string nativeRoot: {
    const configured = String(Quickshell.env("VIBRANIUM_NATIVE_ROOT") ?? "").replace(/\/+$/, "")
    if (configured !== "") return configured
    const home = String(Quickshell.env("HOME") ?? "").replace(/\/+$/, "")
    return home !== "" ? home + "/.local/lib/vibranium" : ""
  }
  readonly property string backendPath: root.configuredPath !== ""
    ? root.configuredPath
    : root.nativeRoot !== ""
      ? root.nativeRoot + "/current/bin/vb-yt-music"
      : ""
  readonly property string socketPath: {
    const runtime = String(Quickshell.env("XDG_RUNTIME_DIR") ?? "").replace(/\/+$/, "")
    return runtime !== "" ? runtime + "/vibranium/yt-music.sock" : ""
  }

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
  property double _attemptStartedAt: 0
  property bool _daemonLaunched: false
  readonly property int _queueLimit: 128
  readonly property int _startupTimeoutMs: 5000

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
  signal activateRequested()
  // The service announced a deliberate quit (tray / MPRIS). The facade
  // stops wanting a connection (no reconnect, no restart) and the app
  // closes its window. A later open starts the service again.
  signal quitAnnounced()

  function call(command, args, onOk, onFail) {
    return root._request(command, args, onOk, onFail, undefined)
  }

  function request(command, args, onOk, onFail) {
    return root._request(command, args, onOk, onFail, undefined)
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
    // A synchronous failure (no socket path) already settled this entry.
    return root._pending[String(id)] !== undefined ? id : 0
  }

  // Start (or restart after an explicit quit) the connect attempt.
  // The facade calls this on presentation, never the read-only status
  // projection; requests issued while it starts queue here and flush
  // in order on the handshake.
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
    if (root._wantConnect && root.starting) {
      if (!retryTimer.running) retryTimer.restart()
      return
    }
    root.failed = false
    root.failure = ""
    root.lastError = ""
    root._restartRequested = false
    if (root.socketPath === "") {
      root._failStart(root.buildHint, "backend-unavailable")
      return
    }
    root._wantConnect = true
    root.starting = true
    root._attemptStartedAt = Date.now()
    root._daemonLaunched = false
    disconnectTimer.stop()
    backendSocket.connected = true
    retryTimer.restart()
    root._retryTick()
  }

  // Parity with the shared transport's start(): presentation entry
  // points (the facade) use ensureStarted(), which resets the
  // accepting gate itself.
  function start() {
    root.ensureStarted()
  }

  // Explicit quit (Settings): ask the service to shut down, then stop
  // accepting work until ensureStarted() runs again.
  function shutdownBackend() {
    if (root.stopping) return
    root.acceptingRequests = false
    root._restartRequested = false
    root._wantConnect = false
    retryTimer.stop()
    root.stopping = true
    const canSend = backendSocket.connected
    if (canSend) {
      const id = root._nextId++
      root._writeLine(JSON.stringify({ id: id, cmd: "shutdown" }) + "\n")
    }
    root.ready = false
    root.starting = false
    root.failed = false
    root.failure = ""
    root._failAll("backend-stopping", "The YT Music backend is closing.")
    if (canSend)
      disconnectTimer.restart()
    else
      root._finishDisconnect()
  }

  // Parity with the shared transport's stop(): an argument asks the
  // service to shut down; without one this is a plain disconnect.
  function stop(shutdownCommand) {
    if (shutdownCommand) root.shutdownBackend()
    else root.disconnectOnly()
  }

  // Shell-exit detach: drop the socket without asking the service to
  // stop. Playback belongs to vb-yt-music and survives this client.
  function disconnectOnly() {
    root._wantConnect = false
    root._restartRequested = false
    retryTimer.stop()
    disconnectTimer.stop()
    backendSocket.connected = false
    root.ready = false
    root.starting = false
    root.stopping = false
    root._failAll("backend-stopped", "The YT Music backend stopped.")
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

  function _retryTick() {
    if (!root._wantConnect || root.ready) {
      retryTimer.stop()
      return
    }
    if (root.socketPath === "") {
      root._failStart(root.buildHint, "backend-unavailable")
      return
    }
    if (root._attemptStartedAt > 0
        && Date.now() - root._attemptStartedAt > root._startupTimeoutMs) {
      root._failStart(root.lastError !== "" ? root.lastError : root.buildHint,
                      "backend-unavailable")
      return
    }
    if (!root._daemonLaunched && root.backendPath !== "") {
      root._daemonLaunched = true
      daemonProc.command = [root.backendPath, "--daemonize"]
      daemonProc.running = true
    }
    if (!backendSocket.connected) {
      backendSocket.connected = false
      Qt.callLater(function() {
        if (root._wantConnect && !root.ready) backendSocket.connected = true
      })
    }
  }

  function _finishDisconnect() {
    backendSocket.connected = false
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
    retryTimer.stop()
    backendSocket.connected = false
    root._failAll(code, message)
  }

  function _onSocketConnectedChanged(connectedNow) {
    if (connectedNow) return
    const wasReady = root.ready
    root.ready = false
    if (root.stopping) return
    if (!root._wantConnect) {
      root.starting = false
      if (wasReady)
        root._failAll("backend-stopped", "The YT Music backend stopped.")
      return
    }
    if (wasReady) {
      // Unexpected loss of a handshaked service: in-flight work is
      // settled as stopped, then the retry loop reconnects (and
      // relaunching is harmless when the daemon is merely coming
      // back). Queued work is not replayed across the loss.
      root.starting = true
      root.failed = false
      root.failure = ""
      root._attemptStartedAt = Date.now()
      root._daemonLaunched = false
      root._failAll("backend-stopped", "The YT Music backend stopped.")
      retryTimer.restart()
      root._retryTick()
      return
    }
    // Initial/transient connect failure while the daemon comes up:
    // the retry timer drives the next attempt until the timeout.
    if (!retryTimer.running) retryTimer.restart()
  }

  function _writeLine(line) {
    backendSocket.write(line)
    backendSocket.flush()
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
    else if (message.event === "activateRequested")
      root.activateRequested()
    else if (message.event === "quitting") {
      root.acceptingRequests = false
      root._wantConnect = false
      root._restartRequested = false
      retryTimer.stop()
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
    retryTimer.stop()
    if (message.snapshot !== undefined)
      root.snapshotChanged(message.snapshot ?? ({}))
    root.event(message)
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

  property Socket _socket: Socket {
    id: backendSocket

    path: root.socketPath
    connected: false
    parser: SplitParser {
      onRead: (line) => root._onLine(line)
    }
    onConnectedChanged: root._onSocketConnectedChanged(backendSocket.connected)
  }

  // The one-shot `--daemonize` launcher: its parent exits at once and
  // the detached child owns the socket. Relaunching while a service
  // already owns the socket exits harmlessly in the launcher.
  property Process _daemonProcess: Process {
    id: daemonProc

    command: []
    running: false
  }

  property Timer _retryTimer: Timer {
    id: retryTimer

    interval: 400
    repeat: true
    onTriggered: root._retryTick()
  }

  property Timer _disconnectTimer: Timer {
    id: disconnectTimer

    interval: 30
    repeat: false
    onTriggered: root._finishDisconnect()
  }
}
