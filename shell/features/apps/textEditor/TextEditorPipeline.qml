pragma ComponentBehavior: Bound

import QtQml
import qs.features.apps.textEditor

// The ordered mutation pipeline between the window and the service.
// Exactly one mutation is in flight at a time, so the revision a reply
// confirms is unambiguous and edits apply in capture order. The pipeline
// owns dispatch, queueing and generation fencing only; applying results
// (meta, splices, cursor, Vim projection) stays with the window, which
// connects to `settled`/`failed`/`dropped`.
QtObject {
  id: root

  // Bound by the window: the active document and its last acknowledged
  // backend revision / readiness.
  required property string docId
  required property int seq
  required property bool ready

  property var queue: []
  property bool inFlight: false
  readonly property bool pending: root.inFlight || root.queue.length > 0

  // Bumped on every backend (re)connect. Replies captured against an
  // older generation are dropped: their backend is gone and the reseed
  // that follows already carries their local effects.
  property int generation: 0

  signal settled(var entry, var result)
  signal failed(var entry)
  signal dropped(var entry)

  function enqueue(entry) {
    root.queue.push(entry)
    root.pump()
  }

  function clearQueue() {
    root.queue = []
  }

  // A (re)connect reseeds from the projections, whose text already
  // carries every queued intention's local effect: restart empty.
  function resetGeneration() {
    root.generation++
    root.queue = []
    root.inFlight = false
  }

  function pump() {
    if (root.inFlight) return
    if (!root.ready) return
    if (root.queue.length === 0) return
    const entry = root.queue[0]
    if (entry.doc !== root.docId) {
      // Belongs to a tab that is no longer active; its stash was marked
      // for resync and the intention is dropped rather than misapplied.
      root.queue.shift()
      root.dropped(entry)
      root.pump()
      return
    }
    root.queue.shift()
    entry._gen = root.generation
    root.inFlight = true
    const done = result => root._done(entry, result)
    const fail = () => root._failed(entry)
    switch (entry.kind) {
      case "edit":
        TextEditorBackend.editDoc(entry.doc, root.seq, entry.start, entry.end,
          entry.removed, entry.text, entry.cursorBefore, entry.cursorAfter,
          entry.standalone, done, fail)
        break
      case "vim":
        TextEditorBackend.vimKey(entry.doc, entry.key, entry.cursor, entry.hasCursor,
          entry.viewTopLine, entry.viewBottomLine, done, fail)
        break
      case "paste":
        TextEditorBackend.vimPaste(entry.doc, entry.text, entry.cursor, entry.hasCursor,
          done, fail)
        break
      case "undo":
        TextEditorBackend.historyStep(entry.doc, entry.count, false, done, fail)
        break
      case "redo":
        TextEditorBackend.historyStep(entry.doc, entry.count, true, done, fail)
        break
      case "replaceAll":
        TextEditorBackend.replaceAll(entry.doc, entry.query, entry.replacement, false,
          entry.cursor,
          result => { done(result) },
          () => { fail() })
        break
      case "resolve":
        TextEditorBackend.conflictResolve(entry.doc, entry.action, entry.path, done, fail)
        break
      case "vimSetEnabled":
        TextEditorBackend.vimSetEnabled(entry.doc, entry.enabled, entry.cursor, done, fail)
        break
      default:
        root.inFlight = false
        root.pump()
    }
  }

  function _done(entry, result) {
    root.inFlight = false
    if (entry._gen !== undefined && entry._gen !== root.generation) {
      root.dropped(entry)
      root.pump()
      return
    }
    root.settled(entry, result)
  }

  function _failed(entry) {
    root.inFlight = false
    // Queued intentions behind a failed one are dropped with it; the
    // reseed on reconnect recaptures their local effects.
    root.queue = []
    root.failed(entry)
  }
}
