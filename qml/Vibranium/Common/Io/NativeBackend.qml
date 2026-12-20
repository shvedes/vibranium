pragma ComponentBehavior: Bound

import QtQml
import Vibranium.Host 1.0
import Vibranium.Common.Context 1.0

// A client for a child process that exchanges newline-delimited JSON.
QtObject {
  id: root

  required property list<string> command
  required property string serviceName
  property string buildHint: "The native backend could not start."
  property string stoppedMessage: "The native backend stopped."
  property string cancelReadCommand: ""
  property string cancelOperationCommand: ""
  property int startupTimeout: 5000
  // Zero accepts any handshake. A backend that speaks a numbered protocol
  // sets this so an old binary cannot quietly serve a newer QML caller.
  property int requiredProtocol: 0
  // Picker helper sessions opt into a private process group so teardown
  // can kill a helper blocked in a filesystem call.
  property bool processGroup: false

  property bool ready: false
  property bool starting: false
  property bool stopping: false
  property bool acceptingRequests: true
  property bool failed: false
  property string failure: ""
  property string lastError: ""
  readonly property bool available: root.ready || root.starting
  readonly property bool processRunning: proc.running

  property double _nextId: 1
  // Bumped on every process launch. Queued requests carry the generation
  // they were admitted under; entries from an older generation are failed
  // at flush time instead of being replayed to the replacement process,
  // whose state cannot know about them (reseeding is the caller's job).
  property int _generation: 0
  property var _pending: ({})
  // A bounded admission queue. The backend rejects a 129th pending job, so
  // queueing here without a limit would only move the pressure into QML, where
  // a saturated process could no longer be closed or cancelled.
  property var _queue: []
  property double _queuedBytes: 0
  property int maxPendingRequests: 128
  property double maxQueuedBytes: 16 * 1024 * 1024
  readonly property int _maxLineBytes: 8 * 1024 * 1024
  property bool _restartRequested: false

  // Raw backend events: {@code ready}, {@code changed} and {@code progress}.
  // Consumers read `event` and ignore kinds they do not understand, which
  // leaves room for the backend to grow without a QML schema change.
  signal event(var payload)

  function start() {
    if (!root.acceptingRequests) return
    if (root.stopping) {
      root._restartRequested = true
      return
    }
    if (proc.running) return
    // A launch issued earlier in this same turn has not flipped
    // proc.running yet; bumping the generation again would orphan every
    // request queued since (they are tagged with the previous value and
    // failed at flush). One generation per actual launch.
    if (root.starting) return
    root._generation++
    root._restartRequested = false
    root.starting = true
    root.failed = false
    root.failure = ""
    root.lastError = ""
    proc.stdinEnabled = true
    proc.running = true
    startupTimer.restart()
  }

  function stop(shutdownCommand) {
    root._restartRequested = false
    startupTimer.stop()
    if (!root.stopping && proc.running) {
      root.stopping = true
      if (root.ready && shutdownCommand)
        root._write({ id: root._nextId++, cmd: shutdownCommand, interactive: true })
      proc.stdinEnabled = false
    }
    root.ready = false
    root.starting = false
    root.failed = false
    root.failure = ""
    root._failAll("backend-stopping", "The native backend is closing.")
  }

  function killProcessGroup() {
    if (proc.running) proc.killGroup()
  }

  function _restartIfRequested() {
    if (root._restartRequested) root.start()
  }

  // JSON.stringify escapes isolated surrogates. Count a UTF-16 pair as
  // four bytes and avoid allocating a second copy of a large message.
  function _wireBytes(line) {
    let bytes = line.length
    for (let i = line.search(/[^\x00-\x7f]/); i >= 0 && i < line.length; i++) {
      const code = line.charCodeAt(i)
      if (code < 128) continue
      if (code < 2048) ++bytes
      else if (code >= 0xd800 && code < 0xdc00) {
        bytes += 2
        ++i
      } else bytes += 2
    }
    return bytes
  }

  // Queue until the handshake. Id-tagged events keep the request pending
  // until its final reply. Untagged events go to the public event signal.
  function request(command, args, onOk, onFail, onEvent, owner) {
    if (!root.acceptingRequests) return 0
    // A request issued while the process is stopping belongs to no live
    // generation. On a final close (no restart requested) settle it now.
    // When a restart is already requested, the caller is a reopen racing
    // the exit: queue it against the next generation instead, so the
    // fresh process receives it at its handshake flush.
    if (root.stopping && !root._restartRequested) {
      if (typeof onFail === "function")
        onFail({ code: "backend-stopping", message: "The native backend is closing." })
      return 0
    }
    const id = root._nextId++
    const message = Object.assign({}, args, { id: id, cmd: command, interactive: true })
    const line = JSON.stringify(message) + "\n"
    // JsonChannel caps the UTF-8 payload excluding the newline. A rejected
    // frame has no id in the native error event and could never settle here.
    // Small immediate writes fit even at three bytes per UTF-16 code unit.
    const bytes = root.ready && line.length * 3 <= root._maxLineBytes
      ? 0 : root._wireBytes(line)
    if (bytes > root._maxLineBytes + 1) {
      if (typeof onFail === "function")
        onFail({ code: "too-large", message: "The native request exceeds the 8 MiB limit." })
      return 0
    }
    const cancelRead = command !== "" && command === root.cancelReadCommand
    // Queued entries are already pending. A live backend accepts cancellation
    // outside normal admission, with at most one reply slot per original job.
    const cancelOperation = command !== "" && command === root.cancelOperationCommand
    const reserve = !root.ready ? 0 : cancelOperation ? 2 : cancelRead ? 1 : 0
    const limit = root.maxPendingRequests * (1 + reserve)
    if (Object.keys(root._pending).length >= limit
        || (!root.ready && root._queuedBytes + bytes > root.maxQueuedBytes)) {
      // Rejection is visible to the caller; a mutation is never dropped
      // silently, and the window stays cancellable under pressure.
      if (typeof onFail === "function")
        onFail({ code: "busy", message: "The native request queue is full" })
      return 0
    }
    root._pending[String(id)] = {
      onOk: onOk, onFail: onFail, onEvent: onEvent, owner: owner,
      replaceKey: cancelRead ? undefined : message.replaceKey
    }
    if (root.ready) {
      root._writeLine(line)
      return id
    }
    if (!proc.running && !root.stopping) root.start()
    else if (!startupTimer.running) startupTimer.restart()
    root._queue.push({ id: id, line: line, bytes: bytes,
      generation: root.stopping ? root._generation + 1 : root._generation })
    root._queuedBytes += bytes
    return id
  }

  function release(owner) {
    const cancelKeys = new Set()
    for (const id of Object.keys(root._pending)) {
      const entry = root._pending[id]
      if (entry.owner !== owner) continue
      if (entry.replaceKey) cancelKeys.add(entry.replaceKey)
      delete root._pending[id]
    }
    for (const queued of root._queue) {
      if (root._pending[String(queued.id)] === undefined)
        root._queuedBytes -= queued.bytes
    }
    root._queue = root._queue.filter(queued => root._pending[String(queued.id)] !== undefined)
    root._queuedBytes = Math.max(0, root._queuedBytes)
    if (!root.ready || root.cancelReadCommand === "") return
    for (const entry of Object.values(root._pending)) cancelKeys.delete(entry.replaceKey)
    for (const key of cancelKeys) root.request(root.cancelReadCommand, { replaceKey: key })
  }

  function withdraw(id) {
    const index = root._queue.findIndex(queued => queued.id === id)
    if (index < 0) return false
    root._queuedBytes = Math.max(0, root._queuedBytes - root._queue[index].bytes)
    root._queue.splice(index, 1)
    const entry = root._pending[String(id)]
    delete root._pending[String(id)]
    if (typeof entry?.onFail === "function")
      entry.onFail({ code: "cancelled", message: "The operation was cancelled." })
    return true
  }

  // A process that cannot be launched has no stderr line to explain itself;
  // the timeout is the only signal QML gets. A build hint is more useful than
  // a generic failure, and a late ready still clears it.
  function _stalled() {
    if (root.ready) return
    root.starting = false
    root.failed = true
    root.failure = root.lastError !== "" ? root.lastError : root.buildHint
    root._failAll("backend-unavailable", root.failure)
  }

  function _write(message) {
    root._writeLine(JSON.stringify(message) + "\n")
  }

  function _writeLine(line) {
    proc.write(line)
  }

  function _flush() {
    const queued = root._queue
    root._queue = []
    root._queuedBytes = 0
    for (let i = 0; i < queued.length; i++) {
      const entry = queued[i]
      if (entry.generation !== root._generation) {
        const pending = root._pending[String(entry.id)]
        delete root._pending[String(entry.id)]
        if (typeof pending?.onFail === "function")
          pending.onFail({ code: "backend-unavailable",
                           message: "The native backend restarted before the request was sent." })
        continue
      }
      root._writeLine(entry.line)
    }
  }

  function _failAll(code, message) {
    const pending = root._pending
    root._pending = ({})
    root._queue = []
    root._queuedBytes = 0
    for (const entry of Object.values(pending)) {
      if (typeof entry.onFail === "function")
        entry.onFail({ code: code, message: message })
    }
  }

  function _onLine(line) {
    if (root.stopping) return
    const text = String(line ?? "")
    if (text.length === 0) return
    let message = null
    try {
      message = JSON.parse(text)
    } catch (error) {
      VbContext.log.warn(root.serviceName, "unreadable backend line: " + text.slice(0, 160))
      return
    }
    if (message === null || typeof message !== "object") return

    if (message.event === "ready") {
      const protocol = Number(message.protocol ?? 0)
      if (root.requiredProtocol > 0 && protocol !== root.requiredProtocol) {
        root.ready = false
        root.starting = false
        root.failed = true
        root.failure = root.buildHint + " (backend protocol " + protocol
          + ", expected " + root.requiredProtocol + ")"
        startupTimer.stop()
        root.lastError = root.failure
        root._failAll("protocol-mismatch", root.failure)
        proc.running = false
        return
      }
      root.ready = true
      root.starting = false
      root.failed = false
      root.failure = ""
      startupTimer.stop()
      root._flush()
      root.event(message)
      return
    }
    if (message.event === "error") {
      root.lastError = String(message.message ?? "")
      VbContext.log.warn(root.serviceName, root.lastError)
      root.event(message)
      return
    }
    if (typeof message.event === "string") {
      if (message.id === undefined) {
        root.event(message)
      } else {
        const entry = root._pending[String(message.id)]
        if (typeof entry?.onEvent === "function") entry.onEvent(message)
      }
      return
    }

    const key = String(message.id ?? "")
    const entry = root._pending[key]
    if (!entry) return
    delete root._pending[key]
    if (message.ok === true) {
      if (typeof entry.onOk === "function") entry.onOk(message.result ?? {})
      return
    }
    const error = message.error && typeof message.error === "object"
      ? message.error
      : { code: "failed", message: "The operation failed" }
    if (typeof entry.onFail === "function") entry.onFail(error)
  }

  // One process at a time. A killed or crashed backend rejects work that was
  // in flight instead of leaving its callbacks waiting forever; the next
  // request starts a fresh process and the queue is drained on its handshake.
  property VbProcess _proc: VbProcess {
    id: proc
    command: root.command
    processGroup: root.processGroup

    stdout: VbSplitParser {
      onRead: (line) => root._onLine(line)
    }
    stderr: VbSplitParser {
      onRead: (line) => {
        const text = String(line ?? "").trim()
        if (text !== "") root.lastError = text
      }
    }

    onExited: (exitCode) => {
      if (root.stopping) {
        root.stopping = false
        Qt.callLater(root._restartIfRequested)
        return
      }
      const wasReady = root.ready
      root.ready = false
      root.starting = false
      startupTimer.stop()
      if (wasReady) root.failure = root.stoppedMessage
      else if (root.lastError === "")
        root.failure = root.buildHint
      else
        root.failure = root.lastError
      root.failed = true
      root._failAll("backend-unavailable", root.failure)
    }
  }

  property Timer _startupTimer: Timer {
    id: startupTimer
    interval: root.startupTimeout
    onTriggered: root._stalled()
  }
}
