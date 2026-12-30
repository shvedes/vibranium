pragma Singleton
pragma ComponentBehavior: Bound

import QtQml

// The Text Editor's native document service client (protocol 2). The
// service owns every document, its history and its Vim state; since the
// single-process refactor it runs in-process on a dedicated worker thread.
// This object keeps the same asynchronous request/event surface the shared
// NativeBackend transport exposed. The window keeps a rendering projection
// of the active document, sends editing intentions through one ordered
// mutation pipeline, and applies the authoritative changes replies carry
// back. Seeding (loadText) is chunked because a request line is capped at
// 8 MiB; chunk boundaries never split a surrogate pair.
QtObject {
  id: root

  readonly property var _backendBridge: TextEditorNativeBackend

  property bool acceptingRequests: true
  readonly property int requiredProtocol: 2
  property string cancelReadCommand: ""
  property string cancelOperationCommand: ""

  readonly property bool ready: root._backendBridge ? root._backendBridge.ready : false
  readonly property bool starting: root._backendBridge ? root._backendBridge.starting : false
  readonly property bool stopping: root._backendBridge ? root._backendBridge.stopping : false
  readonly property bool failed: root._backendBridge ? root._backendBridge.failed : false
  readonly property string failure: root._backendBridge ? root._backendBridge.failure : ""
  readonly property string lastError: root._backendBridge ? root._backendBridge.lastError : ""
  readonly property bool available: root.ready || root.starting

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

  function start() {
    if (!root._backendBridge) return
    root._syncBridge()
    root._backendBridge.start()
  }

  function stop(shutdownCommand) {
    if (!root._backendBridge) return
    root._backendBridge.stop(shutdownCommand ?? "")
  }

  function release(owner) {
    if (root._backendBridge) root._backendBridge.release(owner)
  }

  function withdraw(id) {
    return root._backendBridge ? root._backendBridge.withdraw(id) : false
  }

  readonly property int chunkChars: 131072

  signal saveSettled(bool ok)
  signal conflict(var payload)
  signal saveError(var payload)

  property int _saves: 0
  readonly property bool savePending: root._saves > 0

  // Mirror of the service's journal-write state, published by event.
  property bool journalPending: false

  property Connections events: Connections {
    target: root
    function onEvent(payload) {
      if (payload === null || payload === undefined) return
      if (payload.event === "conflict") root.conflict(payload)
      else if (payload.event === "saveError") root.saveError(payload)
      else if (payload.event === "journal") root.journalPending = payload.pending === true
    }
  }

  function startSession() {
    root.acceptingRequests = true
    root.start()
  }

  function endSession() {
    root.acceptingRequests = false
    root.stop("shutdown")
  }

  function _bridgeReady() {
    return root._backendBridge !== null && root._backendBridge !== undefined
  }

  function setHistoryPath(path) {
    if (path !== "" && root._bridgeReady()) root._backendBridge.setHistoryPath(path)
  }

  function setUndoLimit(limit, docId, onOk) {
    if (!root._bridgeReady()) return 0
    return root._backendBridge.setUndoLimit(limit, docId || "", onOk)
  }

  function setAutoSave(enabled) {
    if (root._bridgeReady())
      root._backendBridge.setAutoSave(enabled === true)
  }

  function _sliceSafe(text, at, end) {
    if (end > at && end < text.length) {
      const high = text.charCodeAt(end - 1)
      const low = text.charCodeAt(end)
      if (high >= 0xD800 && high <= 0xDBFF && low >= 0xDC00 && low <= 0xDFFF) return end - 1
    }
    return end
  }

  function _upload(docId, kind, text, clean, path, onOk, onFail) {
    if (docId === "" || text === undefined || text === null) return
    if (!root._bridgeReady()) return
    // Parts upload chunk-by-chunk without joining: a large document's
    // fetched parts become the service upload directly.
    const pieces = Array.isArray(text) ? text : [text]
    let length = 0
    for (const piece of pieces) length += piece.length
    root._backendBridge.blobBegin(docId, kind, length, path || "")
    for (const piece of pieces) {
      let at = 0
      while (at < piece.length) {
        const end = root._sliceSafe(piece, at, Math.min(piece.length, at + root.chunkChars))
        root._backendBridge.blobChunk(docId, kind, piece.slice(at, end))
        at = end
      }
    }
    root._backendBridge.blobEnd(docId, kind, clean === true, onOk, onFail)
  }

  // Install text as a document (load / reseed / recovery). `saved` is the
  // saved snapshot when it differs from the live text.
  function loadDoc(docId, text, saved, path, onOk, onFail) {
    if (docId === "" || text === undefined || text === null) return
    const hasSaved = saved !== undefined && saved !== null && saved !== text
    if (hasSaved) {
      root._upload(docId, "text", text, false, path)
      root._upload(docId, "saved", saved, false, path, onOk, onFail)
    } else {
      root._upload(docId, "text", text, true, path, onOk, onFail)
    }
  }

  // Replace only the saved snapshot (fallback-save recovery).
  function seedSaved(docId, text, onOk, onFail) {
    if (docId === "" || text === undefined || text === null) return
    root._upload(docId, "saved", text, false, "", onOk, onFail)
  }

  function createDoc(docId, path, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.createDoc(docId, path || "", onOk, onFail)
  }

  function openDoc(docId, path, onOk, onFail) {
    if (docId === "" || path === "" || !root._bridgeReady()) return 0
    return root._backendBridge.openDoc(docId, path, onOk, onFail)
  }

  function editDoc(docId, baseSeq, start, end, removed, text, cursorBefore, cursorAfter,
                   standalone, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.editDoc(docId, baseSeq, start, end, removed, text,
      cursorBefore, cursorAfter, standalone === true, onOk, onFail)
  }

  function vimKey(docId, key, cursor, hasCursor, viewTopLine, viewBottomLine, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.vimKey(docId, key, cursor, hasCursor === true,
      viewTopLine, viewBottomLine, onOk, onFail)
  }

  function vimPaste(docId, text, cursor, hasCursor, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.vimPaste(docId, text, cursor, hasCursor === true,
      onOk, onFail)
  }

  function vimGet(docId, cursor, hasCursor, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.vimGet(docId, cursor, hasCursor === true, onOk, onFail)
  }

  function vimSetEnabled(docId, enabled, cursor, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.vimSetEnabled(docId, enabled === true, cursor, onOk, onFail)
  }

  function historyStep(docId, count, towardsRedo, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.historyStep(docId, count, towardsRedo === true,
      onOk, onFail)
  }

  function replaceAll(docId, query, replacement, matchCase, cursor, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.replaceAll(docId, query, replacement,
      matchCase === true, cursor, onOk, onFail)
  }

  function analyse(docId, revision, count, diff, format, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.analyse(docId, revision, count === true,
      diff === true, format, onOk, onFail)
  }

  function findAll(docId, query, matchCase, limit, revision, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.findAll(docId, query, matchCase === true,
      limit, revision, onOk, onFail)
  }

  function getRange(docId, start, end, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.getRange(docId, start, end, onOk, onFail)
  }

  // Write the service's document atomically to `path`. The reply arrives
  // after the bytes are durable and carries the authoritative metadata.
  function saveDoc(docId, path, force, onOk, onFail) {
    if (docId === "" || path === "" || !root._bridgeReady()) return false
    root._saves++
    const id = root._backendBridge.saveDoc(docId, path, force === true,
      result => {
        root._saves--
        if (typeof onOk === "function") onOk(result)
        root.saveSettled(true)
      },
      error => {
        root._saves--
        if (typeof onFail === "function") onFail(error)
        root.saveSettled(false)
      })
    if (id === 0) {
      root._saves--
      return false
    }
    return true
  }

  function flushHistory(docId, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.flushHistory(docId, onOk, onFail)
  }

  function conflictResolve(docId, action, path, onOk, onFail) {
    if (docId === "" || !root._bridgeReady()) return 0
    return root._backendBridge.conflictResolve(docId, action, path || "",
      onOk, onFail)
  }

  function reportPosition(docId, line) {
    if (docId === "" || !(line >= 1) || !root._bridgeReady()) return
    root._backendBridge.reportPosition(docId, line)
  }

  function dropDoc(docId) {
    if (docId === "" || !root._bridgeReady()) return
    root._backendBridge.dropDoc(docId)
  }
}
