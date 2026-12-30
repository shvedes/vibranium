pragma ComponentBehavior: Bound

import QtQml
import QtQuick
import "lib/RevisionCache.js" as RevisionCache

// Bounded single-reader thumbnail queue and the shared thumbnail/card types
// used by the viewer's image strip and the welcome shelves.
//
// The window owns the revision sequence (`thumbnailRevisionSeq`), the backend
// (`backend`) and the path/url conversion verbs (`pathOf`, `fileUrl`,
// `normalizeFileUrl`); this queue is the single writer of the pending and
// decoding slots. Nothing here keeps a parallel cache: a save bumps the
// window's revision, which changes `versionedSource` on every live card and
// retires the old request before a stale pixmap can win.
//
// Lifetime: a card queues itself on construction (`Component.onCompleted`) and
// retires itself on destruction; the watchdog timer is stopped whenever the
// slot is idle or the window is tearing down (`root._destroying`), so no
// callback can survive the window.
QtObject {
  id: root

  required property var window
  required property var backend
  required property int thumbnailRevisionSeq

  // Qt loads local asynchronous images on one reader thread. Keep at most
  // one thumbnail in that thread's queue so opening a picture can jump in
  // between previews and recently visible cards can overtake buffered cells.
  property var pendingThumbnails: []
  property Item decodingThumbnail: null
  property VideoPreviewQueue videoPreviews: VideoPreviewQueue {
    backend: root.backend
  }
  property Timer thumbnailWatchdog: Timer {
    interval: 12000
    repeat: false
    onTriggered: {
      const stalled = root.decodingThumbnail
      if (stalled === null) return
      root.decodingThumbnail = null
      // Detach the source so its late Ready cannot paint into a card that has
      // moved on, then let the next queued preview take the slot.
      // qmllint disable missing-property
      if (stalled.status !== Image.Ready && stalled.status !== Image.Error)
        stalled._decodeSource = ""
      // qmllint enable missing-property
      if (root.pendingThumbnails.length > 0) Qt.callLater(root.startThumbnail)
    }
  }

  function versionedSource(source) {
    if (source === "" || root.thumbnailRevisionSeq === 0) return source
    return RevisionCache.versioned(String(source),
      root.window.normalizeFileUrl(String(source)), root.window._thumbnailRevisions)
  }

  function queueThumbnail(item) {
    root.retireThumbnail(item)
    if (String(item.versionedSource) === "") return
    root.pendingThumbnails.push(item)
    Qt.callLater(root.startThumbnail)
  }

  function retireThumbnail(item) {
    const index = root.pendingThumbnails.indexOf(item)
    if (index >= 0) root.pendingThumbnails.splice(index, 1)
    if (root.decodingThumbnail !== item) return
    root.decodingThumbnail = null
    root.thumbnailWatchdog.stop()
    if (root.pendingThumbnails.length > 0) Qt.callLater(root.startThumbnail)
  }

  function startThumbnail() {
    if (root.window._destroying || root.decodingThumbnail !== null) return
    const pending = root.pendingThumbnails
    if (pending.length === 0) return
    let next = 0
    for (let i = 1; i < pending.length; i++) {
      if (pending[i].decodePriority < pending[next].decodePriority) next = i
    }
    const item = pending.splice(next, 1)[0]
    root.decodingThumbnail = item
    // One unreadable or stalled source owns the single reader thread until
    // it reports a terminal status. Cap that wait so a bad file cannot freeze
    // every thumbnail behind it.
    root.thumbnailWatchdog.restart()
    item.startDecode()
  }
}
