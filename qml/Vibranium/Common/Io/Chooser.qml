pragma ComponentBehavior: Bound

import QtQml
import QtQuick.Dialogs
import Vibranium.Host 1.0

// Per-window async file chooser over the FileChooser portal client
// (VbChooser, Vibranium.Host), with the degraded local fallback the
// shared-library design calls for: when the portal has no owner or
// no FileChooser interface, the backend finishes the request with
// error "portal-unavailable" and this type re-issues the same
// request against a plain Qt FileDialog instead of dropping it.
// The fallback carries modes, title, accept label, filters and the
// current folder/file; portal choices have no FileDialog equivalent
// and are dropped there, which the result map reports as an empty
// choices object like any choice-less answer.
//
// One live request per instance, exactly like the shell's
// FilePicker.ask: open while busy returns 0 and changes
// nothing. The result map mirrors the backend's: response (0
// success, 1 cancelled, 2 error), uris, paths, writable, filter
// ({name, patterns:[{type,pattern}]} or {}), choices, error.
QtObject {
  id: root

  // The window the portal request is parented to (its xdg-foreign
  // handle is derived by the backend). Null means unparented.
  property var parentWindow: null
  readonly property bool busy: backend.busy || root._fallbackLive
  readonly property bool available: backend.available

  signal finished(int requestId, var result)

  property var _pendingOptions: null
  property int _pendingId: 0
  property bool _fallbackLive: false
  property bool _fallbackFolder: false

  function open(options) {
    if (root.busy) return 0
    root._pendingOptions = options || {}
    const rid = backend.open(root._pendingOptions)
    if (rid === 0) {
      root._pendingOptions = null
      return 0
    }
    root._pendingId = rid
    return rid
  }

  function cancel(requestId) {
    const rid = Number(requestId)
    if (root._fallbackLive) {
      if (rid !== root._pendingId) return
      const dialog = root._fallbackFolder ? folderFallback : fallback
      dialog.close()
      root._finishFallback(1, [], [], "")
      return
    }
    backend.cancel(rid)
  }

  function _result(response, uris, paths, writable, filter, choices, error) {
    return {
      response: response, uris: uris, paths: paths, writable: writable,
      filter: filter, choices: choices, error: error
    }
  }

  function _finishFallback(response, uris, paths, error) {
    // Exactly one finished per request: cancel closes the dialog
    // and then finishes here, and close raising onRejected
    // re-enters synchronously. The live flag flips on the first
    // finish, so the re-entrant (or any repeated) call is inert
    // instead of emitting a second finished with id 0.
    if (!root._fallbackLive) return
    const rid = root._pendingId
    root._fallbackLive = false
    root._pendingOptions = null
    root._pendingId = 0
    root.finished(rid, root._result(response, uris, paths, false, {}, {}, error))
  }

  function _fileUrl(path) {
    const text = String(path ?? "")
    if (text === "") return ""
    return text.startsWith("file:") ? text : "file://" + text
  }

  function _pathOf(url, index) {
    // Prefer the dialog's native filePath when the implementation
    // exposes one: it carries the filesystem path directly, so a
    // non-UTF8 name survives instead of being mangled by URI
    // decoding. Stock QtQuick FileDialog publishes no filePath
    // (verified in the Qt 6.12 qmltypes), so the URI decode below
    // is the operative path there; the bracket read keeps the
    // absence inert instead of raising an unqualified-access error.
    if (index === 0) {
      // qmllint disable missing-property
      const nativePath = fallback["filePath"]
      // qmllint enable missing-property
      if (nativePath !== undefined && nativePath !== null && String(nativePath) !== "")
        return String(nativePath)
    }
    let text = String(url ?? "")
    if (text.startsWith("file://")) text = text.slice("file://".length)
    try { return decodeURIComponent(text) } catch (e) { return text }
  }

  function _openFallback(options, requestId) {
    root._fallbackLive = true
    const mode = String(options.mode ?? "open")
    const folder = String(options.currentFolder ?? "")
    root._fallbackFolder = mode === "folder" || mode === "directory"
    if (root._fallbackFolder) {
      // Qt 6 FileDialog.FileMode has no directory value (only
      // OpenFile/OpenFiles/SaveFile): folder choice is the separate
      // FolderDialog type, which has no currentFile/nameFilters.
      folderFallback.title = String(options.title ?? "")
      folderFallback.acceptLabel = String(options.acceptLabel ?? "")
      folderFallback.currentFolder = root._fileUrl(folder)
      folderFallback.open()
      return
    }
    // No selectMultiple in Qt 6: OpenFiles carries multiple selection.
    // There is also no multiple-save FileMode, so saveFiles degrades
    // to a single SaveFile name in the fallback only.
    fallback.fileMode = mode === "openMultiple" ? FileDialog.OpenFiles
      : mode === "save" || mode === "saveFiles" || mode === "saveMultiple"
        ? FileDialog.SaveFile
      : FileDialog.OpenFile
    fallback.title = String(options.title ?? "")
    fallback.acceptLabel = String(options.acceptLabel ?? "")
    fallback.currentFolder = root._fileUrl(folder)
    // currentFile is a full path; currentName is a bare name inside
    // currentFolder. Both spellings reach the dialog the same way.
    const currentFile = String(options.currentFile ?? "")
    const currentName = String(options.currentName ?? "")
    if (currentFile !== "") fallback.selectedFile = root._fileUrl(currentFile)
    else if (currentName !== "" && folder !== "")
      fallback.selectedFile = root._fileUrl(folder.replace(/\/+$/, "") + "/" + currentName)
    const filters = []
    for (const entry of (options.filters ?? [])) {
      if (typeof entry === "string") {
        filters.push(entry + " (*)")
      } else if (entry !== null && typeof entry === "object") {
        const patterns = []
        for (const pattern of (entry.patterns ?? [])) {
          if (typeof pattern === "string") patterns.push(pattern)
          else if (pattern !== null && typeof pattern === "object")
            patterns.push(String(pattern.pattern ?? ""))
        }
        for (const glob of (entry.globs ?? [])) patterns.push(String(glob))
        for (const mime of (entry.mimes ?? [])) patterns.push(String(mime))
        filters.push(String(entry.name ?? "") + " (" + patterns.join(" ") + ")")
      }
    }
    fallback.nameFilters = filters
    fallback.open()
  }

  property VbChooser _backend: VbChooser {
    id: backend

    parentWindow: root.parentWindow

    onFinished: (requestId, result) => {
      if (result && result.error === "portal-unavailable"
          && requestId === root._pendingId) {
        root._openFallback(root._pendingOptions || {}, requestId)
        return
      }
      if (requestId === root._pendingId) {
        root._pendingOptions = null
        root._pendingId = 0
      }
      root.finished(requestId, result)
    }
  }

  property FileDialog _fallback: FileDialog {
    id: fallback

    parentWindow: root.parentWindow ?? null
    options: FileDialog.DontUseNativeDialog

    onAccepted: {
      const urls = fallback.selectedFiles
      const uris = []
      const paths = []
      for (let i = 0; i < urls.length; i++) {
        const url = urls[i]
        if (String(url ?? "") === "") continue
        uris.push(String(url))
        paths.push(root._pathOf(url, i))
      }
      root._finishFallback(0, uris, paths, "")
    }
    onRejected: root._finishFallback(1, [], [], "")
  }

  property FolderDialog _folderFallback: FolderDialog {
    id: folderFallback

    parentWindow: root.parentWindow ?? null
    options: FolderDialog.DontUseNativeDialog

    onAccepted: {
      const url = folderFallback.selectedFolder
      const uris = []
      const paths = []
      if (String(url ?? "") !== "") {
        uris.push(String(url))
        paths.push(root._pathOf(url, 0))
      }
      root._finishFallback(0, uris, paths, "")
    }
    onRejected: root._finishFallback(1, [], [], "")
  }
}
