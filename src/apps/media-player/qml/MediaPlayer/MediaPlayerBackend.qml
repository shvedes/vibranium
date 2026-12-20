pragma ComponentBehavior: Bound

import QtQml

// The Media Player's native backend client (protocol 1). The backend owns
// computation — metadata probes, preview decoding, export composition,
// encode jobs, MPRIS publication — while this object stays a thin
// asynchronous adapter: the window keeps every interactive/editing
// decision, and sends the committed edit document to compose only at
// export time. Since the single-process refactor the Dispatcher runs
// in-process on a dedicated worker thread; this object keeps the same
// request/event surface the shared NativeBackend transport exposed.
// Chunked document transport stays as-is: a large annotation document
// uploads as ordered text slices (surrogate-safe) and commits when complete.
QtObject {
  id: root

  readonly property var _backendBridge: typeof vbMediaPlayerBackend !== "undefined"
    ? vbMediaPlayerBackend : null

  readonly property int requiredProtocol: 1
  readonly property string buildHint: "The native Media Player backend is missing or incompatible. Run vb-update to install it."
  readonly property string stoppedMessage: "The Media Player backend stopped."

  property bool acceptingRequests: true
  // Cancellation is answered outside ordinary admission (the dispatcher
  // treats `cancel` as a control command), so the reserved reply slots
  // keep the window closable while the queue is saturated.
  property string cancelOperationCommand: "cancel"
  // release(owner) must reach the dispatcher too, not just drop the
  // frontend pending entries: without this, stale tile/preview jobs
  // kept executing in (and clogging) the imagery lanes long after
  // the user navigated away. The dispatcher's cancel by replaceKey
  // is already the mechanism VideoPreviewQueue uses directly.
  property string cancelReadCommand: "cancel"

  readonly property bool ready: root._backendBridge ? root._backendBridge.ready : false
  readonly property bool starting: root._backendBridge ? root._backendBridge.starting : false
  readonly property bool stopping: root._backendBridge ? root._backendBridge.stopping : false
  readonly property bool failed: root._backendBridge ? root._backendBridge.failed : false
  readonly property string failure: root._backendBridge ? root._backendBridge.failure : ""
  readonly property string lastError: root._backendBridge ? root._backendBridge.lastError : ""
  readonly property bool available: root.ready || root.starting

  readonly property int chunkChars: 131072

  signal event(var payload)
  signal mprisCommand(string action, real value)
  signal jobFinished(var payload)
  signal jobProgress(string jobKey, real percent)

  property Connections bridgeEvents: Connections {
    target: root._backendBridge
    function onEvent(payload) { root.event(payload) }
  }

  property Connections events: Connections {
    target: root
    function onEvent(payload) {
      if (payload === null || payload === undefined) return
      if (payload.event === "mprisCommand")
        root.mprisCommand(String(payload.action ?? ""), Number(payload.value ?? 0))
      else if (payload.event === "jobFinished") root.jobFinished(payload)
      else if (payload.event === "jobProgress")
        root.jobProgress(String(payload.jobKey ?? ""), Number(payload.percent ?? 0))
    }
  }

  function _syncBridge() {
    if (!root._backendBridge) return
    root._backendBridge.acceptingRequests = root.acceptingRequests
    root._backendBridge.cancelReadCommand = root.cancelReadCommand
    root._backendBridge.cancelOperationCommand = root.cancelOperationCommand
  }

  Component.onCompleted: root._syncBridge()
  onAcceptingRequestsChanged: root._syncBridge()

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

  function withdraw(id) {
    return root._backendBridge ? root._backendBridge.withdraw(id) : false
  }

  function startSession() {
    root.acceptingRequests = true
    root.start()
  }

  // Shutdown is deferred inside the backend while an encode job it owns
  // outlives the window.
  function endSession() {
    root.acceptingRequests = false
    root.stop("shutdown")
  }

  function setDirty(dirty) {
    if (!root.acceptingRequests) return
    root.request("setState", { dirty: dirty === true })
  }

  function cancelJob(jobKey) {
    if (jobKey === "" || jobKey === undefined || jobKey === null) return
    root.request("cancel", { jobKey: String(jobKey) })
  }

  function probe(path, onOk, onFail) {
    if (path === "") return 0
    return root.request("probe", { path: path }, onOk, onFail)
  }

  function statPath(path, onOk, onFail) {
    if (path === "") return 0
    return root.request("statPath",
      { path: path, replaceKey: "stat:" + path }, onOk, onFail)
  }

  function probeFull(path, onOk, onFail) {
    if (path === "") return 0
    return root.request("probeFull", { path: path }, onOk, onFail)
  }

  function artwork(path, onOk, onFail) {
    if (path === "") return 0
    return root.request("artwork", { path: path }, onOk, onFail)
  }

  function imageInfo(path, onOk, onFail) {
    if (path === "") return 0
    return root.request("imageInfo",
      { path: path, replaceKey: "info:" + path }, onOk, onFail)
  }

  function imageThumb(path, edge, onOk, onFail) {
    if (path === "") return 0
    return root.request("imageThumb",
      { path: path, edge: edge, replaceKey: "thumb:" + path }, onOk, onFail)
  }

  function imagePreview(path, maxW, maxH, onOk, onFail, owner) {
    if (path === "") return 0
    return root.request("imagePreview",
      { path: path, maxW: maxW, maxH: maxH, replaceKey: "preview:" + path },
      onOk, onFail, null, owner)
  }

  function imageTile(args, onOk, onFail, owner) {
    if (!args || !args.path) return 0
    const payload = Object.assign({}, args, {
      replaceKey: "tile:" + args.path + ":" + args.scale + ":" + args.x + ":" + args.y
    })
    return root.request("imageTile", payload, onOk, onFail, null, owner)
  }

  function publishMpris(snapshot) {
    if (!root.acceptingRequests) return
    root.request("mprisPublish", { snapshot: snapshot })
  }

  function encodeTrim(args, onOk, onFail) {
    if (!args || !args.jobKey || !args.srcPath || !args.destPath) return 0
    return root.request("encodeTrim", args, onOk, onFail)
  }

  function busyDetail() {
    return root._backendBridge ? String(root._backendBridge.busyDetail() ?? "") : ""
  }

  function _sliceSafe(text, at, end) {
    if (end > at && end < text.length) {
      const high = text.charCodeAt(end - 1)
      const low = text.charCodeAt(end)
      if (high >= 0xD800 && high <= 0xDBFF && low >= 0xDC00 && low <= 0xDFFF) return end - 1
    }
    return end
  }

  // UTF-8 byte length without allocating another copy of a large string
  // more than necessary: encodeURIComponent output is ASCII, so its
  // length is the byte count (plus the cost of the temporary).
  function _utf8Bytes(text) {
    return unescape(encodeURIComponent(text)).length
  }

  // Compose the committed edit document into `destPath`. Small documents
  // ride one request; large ones upload as ordered slices and commit.
  // `onDone(ok, error)` fires exactly once.
  function composeExport(jobKey, doc, destPath, overwrite, onDone) {
    if (jobKey === "" || !doc || destPath === "") return false
    const text = JSON.stringify(doc)
    const settled = (ok, error) => { if (typeof onDone === "function") onDone(ok, error) }
    // The 8 MiB line cap counts UTF-8 bytes; stay comfortably below it.
    if (text.length < 4000000) {
      const id = root.request("composeExport",
        { jobKey: jobKey, destPath: destPath, overwrite: overwrite === true, doc: doc },
        () => settled(true, null),
        error => settled(false, error))
      return id !== 0
    }
    root.request("exportBegin", { jobKey: jobKey, totalBytes: root._utf8Bytes(text) })
    let at = 0
    let index = 0
    while (at < text.length) {
      const end = root._sliceSafe(text, at, Math.min(text.length, at + root.chunkChars))
      root.request("exportChunk", { jobKey: jobKey, index: index, data: text.slice(at, end) })
      at = end
      index++
    }
    const id = root.request("exportCommit",
      { jobKey: jobKey, destPath: destPath, overwrite: overwrite === true },
      () => settled(true, null),
      error => {
        root.request("exportAbort", { jobKey: jobKey })
        settled(false, error)
      })
    return id !== 0
  }

  function abortExport(jobKey) {
    if (jobKey === "" || jobKey === undefined || jobKey === null) return
    root.request("exportAbort", { jobKey: String(jobKey) })
  }
}
