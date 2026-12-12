pragma Singleton
pragma ComponentBehavior: Bound

import QtQml
import Quickshell
import qs.common

// The Text Editor's native document service client (protocol 2). The
// service owns every document, its history and its Vim state; this object
// is a thin asynchronous adapter. The window keeps a rendering projection
// of the active document, sends editing intentions through one ordered
// mutation pipeline, and applies the authoritative changes replies carry
// back. Seeding (loadText) is chunked because a request line is capped at
// 8 MiB; chunk boundaries never split a surrogate pair.
NativeBackend {
  id: root

  readonly property string configuredPath: String(
    Quickshell.env("VIBRANIUM_TEXT_EDITOR_BACKEND") ?? "")
  readonly property string nativeRoot: {
    var configured = String(Quickshell.env("VIBRANIUM_NATIVE_ROOT") ?? "").replace(/\/+$/, "")
    if (configured !== "") return configured
    var home = String(Quickshell.env("HOME") ?? "").replace(/\/+$/, "")
    return home !== "" ? home + "/.local/lib/vibranium" : ""
  }
  readonly property string backendPath: root.configuredPath !== ""
    ? root.configuredPath
    : root.nativeRoot !== ""
      ? root.nativeRoot + "/current/bin/vb-text-editor"
      : ""

  // The control socket lets vb-update/vb-native ask whether unsaved work
  // would be lost before they restart the shell or replace the runtime.
  // The service derives that answer from its own document states.
  command: [root.backendPath, "--control"]
  serviceName: "textEditor"
  requiredProtocol: 2
  buildHint: "The native Text Editor backend is missing or incompatible. Run vb-update to install it."
  stoppedMessage: "The Text Editor backend stopped."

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

  function setHistoryPath(path) {
    if (path !== "") root.request("setHistoryPath", { path: path })
  }

  function setUndoLimit(limit, docId, onOk) {
    const args = { limit: limit }
    if (docId) args.doc = docId
    return root.request("setUndoLimit", args, onOk)
  }

  function setAutoSave(enabled) {
    root.request("setAutoSave", { enabled: enabled === true, intervalMs: 15000 })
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
    // Parts upload chunk-by-chunk without joining: a large document's
    // fetched parts become the service upload directly.
    const pieces = Array.isArray(text) ? text : [text]
    let length = 0
    for (const piece of pieces) length += piece.length
    root.request("blobBegin", { doc: docId, kind: kind, length: length, path: path || "" })
    for (const piece of pieces) {
      let at = 0
      while (at < piece.length) {
        const end = root._sliceSafe(piece, at, Math.min(piece.length, at + root.chunkChars))
        root.request("blobChunk", { doc: docId, kind: kind, text: piece.slice(at, end) })
        at = end
      }
    }
    root.request("blobEnd", { doc: docId, kind: kind, clean: clean === true }, onOk, onFail)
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
    if (docId === "") return 0
    return root.request("createDoc", { doc: docId, path: path || "" }, onOk, onFail)
  }

  function openDoc(docId, path, onOk, onFail) {
    if (docId === "" || path === "") return 0
    return root.request("open", { doc: docId, path: path }, onOk, onFail)
  }

  function editDoc(docId, baseSeq, start, end, removed, text, cursorBefore, cursorAfter,
                   standalone, onOk, onFail) {
    if (docId === "") return 0
    return root.request("edit", {
      doc: docId, baseSeq: baseSeq, start: start, end: end,
      removed: removed, text: text,
      cursorBefore: cursorBefore, cursorAfter: cursorAfter,
      standalone: standalone === true
    }, onOk, onFail)
  }

  function vimKey(docId, key, cursor, hasCursor, viewTopLine, viewBottomLine, onOk, onFail) {
    if (docId === "") return 0
    const args = { doc: docId, key: key, viewTopLine: viewTopLine, viewBottomLine: viewBottomLine }
    if (hasCursor) args.cursor = cursor
    return root.request("vimKey", args, onOk, onFail)
  }

  function vimPaste(docId, text, cursor, hasCursor, onOk, onFail) {
    if (docId === "") return 0
    const args = { doc: docId, text: text }
    if (hasCursor) args.cursor = cursor
    return root.request("vimPaste", args, onOk, onFail)
  }

  function vimGet(docId, cursor, hasCursor, onOk, onFail) {
    if (docId === "") return 0
    const args = { doc: docId }
    if (hasCursor) args.cursor = cursor
    return root.request("vimGet", args, onOk, onFail)
  }

  function vimSetEnabled(docId, enabled, cursor, onOk, onFail) {
    if (docId === "") return 0
    const args = { doc: docId, enabled: enabled === true }
    if (cursor !== undefined && cursor !== null) args.cursor = cursor
    return root.request("vimSetEnabled", args, onOk, onFail)
  }

  function historyStep(docId, count, towardsRedo, onOk, onFail) {
    if (docId === "") return 0
    return root.request(towardsRedo ? "redo" : "undo",
                        { doc: docId, count: count }, onOk, onFail)
  }

  function replaceAll(docId, query, replacement, matchCase, cursor, onOk, onFail) {
    if (docId === "") return 0
    return root.request("replaceAll", {
      doc: docId, query: query, replacement: replacement,
      matchCase: matchCase === true, cursor: cursor
    }, onOk, onFail)
  }

  function analyse(docId, revision, count, diff, format, onOk, onFail) {
    if (docId === "") return 0
    return root.request("analyse", {
      doc: docId, revision: revision, count: count === true,
      diff: diff === true, format: format
    }, onOk, onFail)
  }

  function findAll(docId, query, matchCase, limit, revision, onOk, onFail) {
    if (docId === "") return 0
    return root.request("findAll", {
      doc: docId, query: query, matchCase: matchCase === true,
      limit: limit, revision: revision
    }, onOk, onFail)
  }

  function getRange(docId, start, end, onOk, onFail) {
    if (docId === "") return 0
    return root.request("getRange", { doc: docId, start: start, end: end }, onOk, onFail)
  }

  // Write the service's document atomically to `path`. The reply arrives
  // after the bytes are durable and carries the authoritative metadata.
  function saveDoc(docId, path, force, onOk, onFail) {
    if (docId === "" || path === "") return false
    root._saves++
    const id = root.request("save", { doc: docId, path: path, force: force === true },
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
    if (docId === "") return 0
    return root.request("flushHistory", { doc: docId }, onOk, onFail)
  }

  function conflictResolve(docId, action, path, onOk, onFail) {
    if (docId === "") return 0
    const args = { doc: docId, action: action }
    if (path) args.path = path
    return root.request("conflictResolve", args, onOk, onFail)
  }

  function reportPosition(docId, line) {
    if (docId === "" || !(line >= 1)) return
    root.request("setPosition", { doc: docId, line: line })
  }

  function dropDoc(docId) {
    if (docId === "") return
    root.request("drop", { doc: docId })
  }
}
